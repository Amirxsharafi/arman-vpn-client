import Foundation
import NetworkExtension
import ArmanCore
import HevSocks5Tunnel

/// iOS system-owned VPN extension. The Go daemon and the packet adapter
/// live in this process; both app targets share persistent data via App Group.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var bridge: HevPacketFlowBridge?

    override func startTunnel(options: [String : NSObject]? = nil,
                              completionHandler: @escaping (Error?) -> Void) {
        guard let shared = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.armanvpn.client.shared") else {
            completionHandler(providerError(1, "The shared App Group container is unavailable."))
            return
        }

        do { try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true) }
        catch { completionHandler(error); return }

        var coreError: NSError?
        guard MobileStart(shared.path, true, &coreError) else {
            completionHandler(coreError ?? providerError(2, "The VPN core could not start."))
            return
        }

        let socksConfig = MobileTunSocksConfig(1280, &coreError)
        if let coreError {
            MobileStop()
            completionHandler(coreError)
            return
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.0.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        let ipv6 = NEIPv6Settings(addresses: ["fd00::1"], networkPrefixLengths: [64])
        ipv6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6
        settings.dnsSettings = NEDNSSettings(servers: ["172.19.0.2"])
        settings.mtu = 1280

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else {
                MobileStop()
                completionHandler(providerError(3, "The tunnel provider was released."))
                return
            }
            if let error { MobileStop(); completionHandler(error); return }
            let packetBridge = HevPacketFlowBridge(packetFlow: self.packetFlow)
            do {
                try packetBridge.start(configuration: socksConfig)
                self.bridge = packetBridge
                completionHandler(nil)
            } catch {
                MobileStop()
                self.setTunnelNetworkSettings(nil) { _ in completionHandler(error) }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        bridge?.stop()
        bridge = nil
        MobileStop()
        setTunnelNetworkSettings(nil) { _ in completionHandler() }
    }

    private func providerError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "ArmanVPN.PacketTunnel", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
