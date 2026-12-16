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

@_silgen_name("hev_socks5_tunnel_is_running")
private func hevTunnelIsRunning() -> Int32

/// Bridges NetworkExtension packet flow to Hev using a Unix datagram socket pair.
/// Each datagram starts with a four-byte network-order address-family prefix.
final class HevPacketFlowBridge {
    enum BridgeError: LocalizedError {
        case socketPairFailed(Int32)
        case tunnelAlreadyStarted
        case nativeStartupFailed
        case nativeStartupTimeout

        var errorDescription: String? {
            switch self {
            case .socketPairFailed(let code): return "Could not create packet bridge socket pair (errno \(code))."
            case .tunnelAlreadyStarted: return "The packet bridge has already been started."
            case .nativeStartupFailed: return "The native tunnel failed during initialization."
            case .nativeStartupTimeout: return "The native tunnel did not become ready in time."
            }
        }
    }

    private let packetFlow: NEPacketTunnelFlow
    private let queue = DispatchQueue(label: "com.armanvpn.packet-flow", qos: .userInitiated)
    private var hevFD: Int32 = -1
    private var flowFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var retrySource: DispatchSourceTimer?
    // Bound queued packets so a stalled native tunnel cannot grow the extension indefinitely.
    private let maxPendingBytes = 4 * 1024 * 1024
    private var pendingPackets: [Data] = []
    private var pendingPacketIndex = 0
    private var pendingBytes = 0
    private let runnerExited = DispatchGroup()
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

        // Retry packets when the non-blocking datagram socket temporarily applies backpressure.
        // A timer avoids a permanently-active writable source when the queue is empty.
        let retry = DispatchSource.makeTimerSource(queue: queue)
        retry.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10))
        retry.setEventHandler { [weak self] in self?.flushPendingPackets() }
        retrySource = retry
        retry.resume()

        runnerExited.enter()
        // Keep the bridge alive for the full lifetime of the blocking native
        // call. A weak capture here can make deinit wait forever on runnerExited
        // if the object is released while the native call is still starting.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { self.runnerExited.leave() }
            let bytes = Array(configuration.utf8)
            let result = bytes.withUnsafeBufferPointer { buffer in
                hevTunnelMainFromString(buffer.baseAddress, UInt32(buffer.count), self.hevFD)
            }
            if result != 0 {
                NSLog("Hev tunnel exited with error: %d", result)
            }
        }

        // Do not tell NetworkExtension that startup succeeded until Hev has
        // parsed its configuration, initialized its event channel and entered
        // the running state. An early native return is a real startup failure.
        let startupDeadline = Date().addingTimeInterval(5)
        while hevTunnelIsRunning() == 0 {
            if runnerExited.wait(timeout: .now()) == .success {
                throw BridgeError.nativeStartupFailed
            }
            guard Date() < startupDeadline else {
                throw BridgeError.nativeStartupTimeout
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        readPacketsFromNetworkExtension()
    }

    private func readPacketsFromNetworkExtension() {
        guard !stopping else { return }
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self, !self.stopping else { return }
            self.queue.async {
                guard !self.stopping else { return }
                for (index, packet) in packets.enumerated() {
                    guard index < protocols.count, !packet.isEmpty else { continue }
                    let family = protocols[index].int32Value
                    guard family == AF_INET || family == AF_INET6 else { continue }
                    var framed = Data()
                    var networkFamily = UInt32(family).bigEndian
                    withUnsafeBytes(of: &networkFamily) { framed.append(contentsOf: $0) }
                    framed.append(packet)

                    // Keep a strict memory bound. If the tunnel remains blocked,
                    // discard the newest packet rather than accumulating without limit.
                    guard framed.count <= self.maxPendingBytes - self.pendingBytes else {
                        NSLog("Hev packet bridge queue full; dropping packet")
                        continue
                    }
                    self.pendingPackets.append(framed)
                    self.pendingBytes += framed.count
                }
                self.flushPendingPackets()
            }
            self.readPacketsFromNetworkExtension()
        }
    }

    /// Runs only on queue. Preserve datagram boundaries and retry EAGAIN without
    /// blocking NetworkExtension's packet-read callback.
    private func flushPendingPackets() {
        while pendingPacketIndex < pendingPackets.count {
            let packet = pendingPackets[pendingPacketIndex]
            let result = packet.withUnsafeBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return send(flowFD, base, rawBuffer.count, 0)
            }
            if result == packet.count {
                pendingBytes -= packet.count
                pendingPacketIndex += 1
                continue
            }
            if result < 0 && errno == EINTR {
                continue
            }
            if result < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                break
            }
            NSLog("Hev packet bridge send failed: %d", result < 0 ? errno : EIO)
            pendingBytes -= packet.count
            pendingPacketIndex += 1
        }

        if pendingPacketIndex == pendingPackets.count {
            pendingPackets.removeAll(keepingCapacity: true)
            pendingPacketIndex = 0
            pendingBytes = 0
        } else if pendingPacketIndex > 64 {
            pendingPackets.removeFirst(pendingPacketIndex)
            pendingPacketIndex = 0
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
        let shouldStop = queue.sync {
            guard !stopping else { return false }
            stopping = true
            pendingPackets.removeAll()
            pendingPacketIndex = 0
            pendingBytes = 0
            return true
        }
        guard shouldStop else { return }
        retrySource?.cancel()
        retrySource = nil
        readSource?.cancel()

        // The native entry point performs configuration and tunnel initialization
        // before it marks the worker as running. Calling quit during that window
        // can set Hev's stop flag before its synchronization channel is ready.
        // Wait until it is running or has already returned before requesting stop.
        while runnerExited.wait(timeout: .now()) == .timedOut && hevTunnelIsRunning() == 0 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if hevTunnelIsRunning() != 0 {
            hevTunnelQuit()
        }

        // The native runner owns hevFD until its blocking entry point returns.
        // Do not close descriptors while it can still be using them.
        runnerExited.wait()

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
