import Foundation
import NetworkExtension
import Darwin

// Bind directly to the stable C ABI. This avoids depending on Xcode's
// generated Clang module map for a static-library XCFramework.
@_silgen_name("hev_socks5_tunnel_main_from_str")
private func hevTunnelMainFromString(
    _ configuration: UnsafePointer<UInt8>?,
    _ length: UInt32,
    _ tunnelFD: Int32
) -> Int32

@_silgen_name("hev_socks5_tunnel_quit")
private func hevTunnelQuit()

/// Bridges NetworkExtension packet flow to Hev using a Unix datagram socket pair.
/// Each datagram starts with a four-byte network-order address-family prefix.
final class HevPacketFlowBridge {
    enum BridgeError: Error {
        case socketPairFailed(Int32)
        case tunnelAlreadyStarted
    }

    private let packetFlow: NEPacketTunnelFlow
    private let queue = DispatchQueue(label: "com.armanvpn.packet-flow", qos: .userInitiated)
    private var hevFD: Int32 = -1
    private var flowFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let stopped = DispatchSemaphore(value: 0)
    private var runnerStarted = false
    private var stopping = false

    init(packetFlow: NEPacketTunnelFlow) { self.packetFlow = packetFlow }

    /// Starts the blocking native runner on a background queue.
    func start(configuration: String) throws {
        guard !runnerStarted else { throw BridgeError.tunnelAlreadyStarted }
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &descriptors) == 0 else {
            throw BridgeError.socketPairFailed(errno)
        }
        hevFD = descriptors[0]
        flowFD = descriptors[1]

        // A closed peer must become an ordinary send error, not SIGPIPE.
        // Hev also ignores SIGPIPE during initialization, but configure both
        // endpoints here so the bridge is safe before its runner starts.
        var noSignal: Int32 = 1
        guard setsockopt(hevFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                         socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(flowFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            let error = errno
            close(hevFD); close(flowFD)
            hevFD = -1; flowFD = -1
            throw BridgeError.socketPairFailed(error)
        }

        let currentFlags = fcntl(flowFD, F_GETFL)
        guard currentFlags >= 0, fcntl(flowFD, F_SETFL, currentFlags | O_NONBLOCK) == 0 else {
            let error = errno
            close(hevFD); close(flowFD)
            hevFD = -1; flowFD = -1
            throw BridgeError.socketPairFailed(error)
        }
        runnerStarted = true

        let source = DispatchSource.makeReadSource(fileDescriptor: flowFD, queue: queue)
        source.setEventHandler { [weak self] in self?.drainHevPackets() }
        readSource = source
        source.resume()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let bytes = Array(configuration.utf8)
            bytes.withUnsafeBufferPointer { buffer in
                _ = hevTunnelMainFromString(buffer.baseAddress, UInt32(buffer.count), self.hevFD)
            }
            self.stopped.signal()
        }
        readPacketsFromNetworkExtension()
    }

    private func readPacketsFromNetworkExtension() {
        guard !stopping else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, !self.stopping else { return }
            for (index, packet) in packets.enumerated() {
                guard index < protocols.count, !packet.isEmpty else { continue }
                let family = protocols[index].int32Value
                guard family == AF_INET || family == AF_INET6 else { continue }
                var framed = Data()
                var networkFamily = UInt32(family).bigEndian
                withUnsafeBytes(of: &networkFamily) { framed.append(contentsOf: $0) }
                framed.append(packet)
                framed.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { return }
                    let sent = send(self.flowFD, base, rawBuffer.count, 0)
                    if sent < 0 && errno != EAGAIN && errno != EWOULDBLOCK {
                        NSLog("Hev packet bridge send failed: %d", errno)
                    }
                }
            }
            self.readPacketsFromNetworkExtension()
        }
    }

    private func drainHevPackets() {
        var packets = [Data]()
        var families = [NSNumber]()
        var buffer = [UInt8](repeating: 0, count: 65_539)
        while true {
            let count = recv(flowFD, &buffer, buffer.count, 0)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                NSLog("Hev packet bridge receive failed: %d", errno)
                break
            }
            guard count > 4 else { continue }
            let value = (UInt32(buffer[0]) << 24) | (UInt32(buffer[1]) << 16)
                | (UInt32(buffer[2]) << 8) | UInt32(buffer[3])
            let family = Int32(bitPattern: value)
            guard family == AF_INET || family == AF_INET6 else {
                NSLog("Hev emitted unsupported address family: %u", value)
                continue
            }
            packets.append(Data(buffer[4..<count]))
            families.append(NSNumber(value: family))
        }
        if !packets.isEmpty { packetFlow.writePackets(packets, withProtocols: families) }
    }

    /// Stops Hev before closing the two socket descriptors owned by this bridge.
    func stop() {
        guard runnerStarted, !stopping else { return }
        stopping = true
        hevTunnelQuit()

        // The native runner owns hevFD until its blocking entry point returns.
        // Never close either endpoint after a timeout: doing so could leave
        // Hev using a descriptor that the OS has already recycled.
        stopped.wait()

        readSource?.cancel()
        readSource = nil
        // Drain any DispatchSource handler already executing before closing
        // the descriptor it watches.
        queue.sync {}
        if hevFD >= 0 { close(hevFD); hevFD = -1 }
        if flowFD >= 0 { close(flowFD); flowFD = -1 }
        runnerStarted = false
    }

    deinit { stop() }
}
