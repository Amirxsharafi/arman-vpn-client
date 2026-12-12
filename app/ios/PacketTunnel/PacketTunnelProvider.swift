import Foundation
import NetworkExtension
import HevSocks5Tunnel

/// iOS system-owned VPN extension. The host app supplies the authenticated
/// SOCKS5 configuration when starting the provider; the Go-core lifecycle
/// and host-side VPN manager are connected in the next integration step.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var bridge: HevPacketFlowBridge?

    override func startTunnel(options: [String : NSObject]? = nil,
                              completionHandler: @escaping (Error?) -> Void) {
        guard let socksConfig = options?["socksConfig"] as? String,
              !socksConfig.isEmpty else {
            completionHandler(NSError(domain: "ArmanVPN.PacketTunnel", code: 1,
                userInfo: [NSLocalizedDescriptionKey:
                    "Missing authenticated SOCKS5 tunnel configuration."]))
            return
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.0.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        settings.dnsSettings = NEDNSSettings(servers: ["172.19.0.2"])
        settings.mtu = 1280

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self else {
                completionHandler(NSError(domain: "ArmanVPN.PacketTunnel", code: 2))
                return
            }
            if let error { completionHandler(error); return }
            let packetBridge = HevPacketFlowBridge(packetFlow: self.packetFlow)
            do {
                try packetBridge.start(configuration: socksConfig)
                self.bridge = packetBridge
                completionHandler(nil)
            } catch {
                self.setTunnelNetworkSettings(nil) { _ in completionHandler(error) }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        bridge?.stop()
        bridge = nil
        setTunnelNetworkSettings(nil) { _ in completionHandler() }
    }
}
