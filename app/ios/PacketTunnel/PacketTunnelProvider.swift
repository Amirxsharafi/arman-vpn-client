import Foundation
import NetworkExtension
import ArmanCore
import HevSocks5Tunnel

/// iOS system-owned VPN extension. The Go daemon stays available to the
/// Flutter UI through the App Group; packet routing is enabled on demand.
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
        guard MobileStart(shared.path, false, &coreError) else {
            completionHandler(coreError ?? providerError(2, "The VPN core could not start."))
            return
        }
        // No default routes are installed until the user turns the VPN on.
        completionHandler(nil)
    }

    override func handleAppMessage(_ messageData: Data,
                                   completionHandler: ((Data?) -> Void)? = nil) {
        guard let message = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any],
              let on = message["on"] as? Bool else {
            completionHandler?(Data("invalid request".utf8))
            return
        }

        if on && bridge != nil {\n            completionHandler?(Data("ok".utf8))\n            return\n        }\n\n        if !on {
            bridge?.stop()
            bridge = nil
            MobileCloseTunListener()
            MobileSetOn(false)
            setTunnelNetworkSettings(nil) { error in
                completionHandler?(Data((error?.localizedDescription ?? "ok").utf8))
            }
            return
        }

        MobileSetOn(true)
        var coreError: NSError?
        let configuredMTU = MobileTunMTU()\n        let mtu = configuredMTU > 0 ? configuredMTU : 1280\n        let socksConfig = MobileTunSocksConfig(mtu, &coreError)
        if let coreError {
            MobileSetOn(false)
            completionHandler?(Data(coreError.localizedDescription.utf8))
            return
        }

        setTunnelNetworkSettings(makeNetworkSettings(mtu: Int(mtu))) { [weak self] error in
            guard let self else {
                MobileStop()
                completionHandler?(Data("provider unavailable".utf8))
                return
            }
            if let error {
                MobileCloseTunListener()
                MobileSetOn(false)
                completionHandler?(Data(error.localizedDescription.utf8))
                return
            }
            let packetBridge = HevPacketFlowBridge(packetFlow: self.packetFlow)
            do {
                try packetBridge.start(configuration: socksConfig)
                self.bridge = packetBridge
                completionHandler?(Data("ok".utf8))
            } catch {
                MobileCloseTunListener()
                MobileSetOn(false)
                self.setTunnelNetworkSettings(nil) { _ in
                    completionHandler?(Data(error.localizedDescription.utf8))
                }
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

    private func makeNetworkSettings(mtu: Int) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.0.0"])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        let ipv6 = NEIPv6Settings(addresses: ["fd00::1"], networkPrefixLengths: [64])
        ipv6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6
        settings.dnsSettings = NEDNSSettings(servers: ["172.19.0.2"])
        settings.mtu = NSNumber(value: mtu)
        return settings
    }

    private func providerError(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "ArmanVPN.PacketTunnel", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
