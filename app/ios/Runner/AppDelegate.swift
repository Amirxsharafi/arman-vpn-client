import UIKit
import Flutter
import NetworkExtension

@main
@objc class AppDelegate: FlutterAppDelegate {
    private let channelName = "arman_vpn/ios"
    private let packetTunnelBundleIdentifier = "com.armanvpn.client.PacketTunnel"
    private let appGroupIdentifier = "group.com.armanvpn.client.shared"

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        GeneratedPluginRegistrant.register(with: self)
        let result = super.application(application, didFinishLaunchingWithOptions: launchOptions)
        if let controller = window?.rootViewController as? FlutterViewController {
            let channel = FlutterMethodChannel(name: channelName, binaryMessenger: controller.binaryMessenger)
            channel.setMethodCallHandler { [weak self] call, result in
                guard let self else { result(FlutterError(code: "unavailable", message: nil, details: nil)); return }
                switch call.method {
                case "sharedContainerPath":
                    guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: self.appGroupIdentifier) else {
                        result(FlutterError(code: "app_group", message: "App Group container unavailable", details: nil))
                        return
                    }
                    result(url.path)
                case "ensureVPN":
                    self.ensureVPN(result: result)
                case "setProxyOn":
                    let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
                    self.sendProviderMessage(["on": on], result: result)
                default:
                    result(FlutterMethodNotImplemented)
                }
            }
        }
        return result
    }

    private func ensureVPN(result: @escaping FlutterResult) {
        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error { result(FlutterError(code: "vpn_preferences", message: error.localizedDescription, details: nil)); return }
            let manager = managers?.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == self.packetTunnelBundleIdentifier
            }) ?? NETunnelProviderManager()
            let tunnel = NETunnelProviderProtocol()
            tunnel.providerBundleIdentifier = self.packetTunnelBundleIdentifier
            tunnel.serverAddress = "Arman VPN"
            manager.protocolConfiguration = tunnel
            manager.localizedDescription = "Arman VPN"
            manager.isEnabled = true
            manager.saveToPreferences { saveError in
                if let saveError { result(FlutterError(code: "vpn_save", message: saveError.localizedDescription, details: nil)); return }
                manager.loadFromPreferences { loadError in
                    if let loadError { result(FlutterError(code: "vpn_load", message: loadError.localizedDescription, details: nil)); return }
                    let status = manager.connection.status
                    if status == .connected {
                        result(nil)
                        return
                    }
                    do {
                        if status != .connecting && status != .reasserting {
                            try manager.connection.startVPNTunnel()
                        }
                        self.waitForTunnelConnection(manager: manager, startedAt: Date(), result: result)
                    } catch {
                        result(FlutterError(code: "vpn_start", message: error.localizedDescription, details: nil))
                    }
                }
            }
        }
    }

    // Do not report success merely because startVPNTunnel() was accepted.
    // The Flutter layer sends its first provider message immediately afterwards,
    // so wait until the extension is actually connected.
    private func waitForTunnelConnection(
        manager: NETunnelProviderManager,
        startedAt: Date,
        result: @escaping FlutterResult
    ) {
        if manager.connection.status == .connected {
            result(nil)
            return
        }
        if Date().timeIntervalSince(startedAt) >= 30 {
            result(FlutterError(
                code: "vpn_connect_timeout",
                message: "Packet Tunnel did not become connected within 30 seconds",
                details: nil
            ))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else {
                result(FlutterError(code: "unavailable", message: "App delegate unavailable", details: nil))
                return
            }
            self.waitForTunnelConnection(manager: manager, startedAt: startedAt, result: result)
        }
    }

    private func sendProviderMessage(_ message: [String: Any], result: @escaping FlutterResult) {
        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error { result(FlutterError(code: "vpn_preferences", message: error.localizedDescription, details: nil)); return }
            guard let manager = managers?.first(where: {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == self.packetTunnelBundleIdentifier
            }), let session = manager.connection as? NETunnelProviderSession else {
                result(FlutterError(code: "vpn_not_configured", message: "VPN is not configured", details: nil))
                return
            }
            do {
                let data = try JSONSerialization.data(withJSONObject: message)
                try session.sendProviderMessage(data) { response in
                    guard let response, let text = String(data: response, encoding: .utf8) else {
                        result(FlutterError(code: "vpn_no_response", message: "VPN extension did not respond", details: nil))
                        return
                    }
                    if text == "ok" { result(nil) }
                    else { result(FlutterError(code: "vpn_provider", message: text, details: nil)) }
                }
            } catch {
                result(FlutterError(code: "vpn_message", message: error.localizedDescription, details: nil))
            }
        }
    }
}
