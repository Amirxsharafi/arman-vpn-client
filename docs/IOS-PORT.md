# iOS port: architecture and implementation plan

Status (2026-12-16): GitHub Actions run `49040308178` completed successfully on `ios-port` (commit `4334bd83d418d1a18255f0ebdf43188c180666e9`). The Go core XCFramework and native Hev XCFramework built, Flutter analysis passed, and Xcode successfully built an unsigned iOS simulator app containing the Packet Tunnel extension. Artifacts: `arman-vpn-ios-core-framework`, `arman-vpn-ios-hev-framework`, and `arman-vpn-ios-simulator` (74.3 MB). The Xcode build-phase cycle was fixed by embedding the Packet Tunnel extension before Flutter's `Thin Binary` phase. This is a compile-time milestone only: it does not establish that the VPN data plane works at runtime or that the app is installable on a physical iPhone. The CI workflow now also builds an unsigned `iphoneos` target to validate device-architecture compilation; that new step is pending its first run. Physical installation/distribution still requires Apple signing and provisioning with the Network Extension and App Group entitlements. The packet-flow investigation is documented in [IOS-PACKET-FLOW-BRIDGE.md](IOS-PACKET-FLOW-BRIDGE.md).

## Repository baseline

- Flutter UI lives in `app/lib`; `app/pubspec.yaml` describes a shared Flutter app and currently has no iOS platform directory in the repository.
- The UI is a client of the Go core's authenticated loopback dashboard API (`X-Local-Token`), not the VPN engine itself. See `app/lib/core/core_api.dart` and `core/doc/DASHBOARD.md`.
- Android embeds the Go daemon in the app process through `gomobile bind -target=android` (`core/mobile`), and starts it from a foreground `VpnService` (`CoreService.kt`).
- Android's packet path is specific to Android: `VpnService.Builder.establish()` supplies a file descriptor, then the bundled `hev-socks5-tunnel` native library converts packets to authenticated SOCKS5 connections to the Go core. `mobile.TunConfig` writes the library configuration.
- The existing macOS target is a desktop app. Its TUN implementation uses a privileged helper/service and macOS utun devices; it is not an iOS Network Extension implementation.

## Required iOS architecture

1. **Flutter iOS Runner**: host the existing Flutter UI and a platform adapter. The current `main.dart` falls through to `CoreProcess` on non-Android platforms, which is not an iOS runtime strategy; add an explicit iOS startup path before enabling an iOS target.
2. **Packet Tunnel extension**: add a separate `NEPacketTunnelProvider` target. It must configure `NEPacketTunnelNetworkSettings`, own the packet tunnel lifecycle, and use `NEPacketTunnelFlow` for packet reads/writes. This is the only supported app architecture for carrying device-wide traffic as a VPN on iOS.
3. **Packet adapter**: implement and test a packetFlow-to-proxy data plane. Source inspection found that the vendored hev library exports `hev_socks5_tunnel_main_from_str(config, length, tun_fd)` and that its macOS packet framing prepends a 32-bit address-family value to each raw IP packet. Its macOS utun creation is disabled on iOS, so the extension must supply its own descriptor. A Unix datagram socket pair is a promising adapter: Swift transfers `NEPacketTunnelFlow` packets over one endpoint while hev reads/writes the other. The exact framing, socket polling, shutdown and packet-size behavior still require iOS build and runtime tests. See [IOS-PACKET-FLOW-BRIDGE.md](IOS-PACKET-FLOW-BRIDGE.md). The Go core already contains shared FakeDNS and SOCKS5 relay primitives, but `core/internal/service` currently enables TUN only through host-specific integrations; do not treat those primitives as a complete packet adapter.
4. **Go core binding**: build the `core/mobile` package for iOS with gomobile/XCFramework. The CI XCFramework build now passes, but extension-process startup, shared data ownership and runtime behavior have not yet been verified. The current `mobile.Start` lifecycle can be reused as a candidate, but it was Android-oriented: it called `useAndroidRoots` (a no-op off Android) and prepared Android-specific `tun2socks.yml`. The Android YAML preparation is gated to Android and `TunConfig` currently returns an explicit unsupported-platform error elsewhere. The successful XCFramework build does not yet provide a packetFlow adapter. `pidfd_other.go` already supplies a non-Android stub for the Android-only pidfd hook. Review CGO/native dependencies and WARP availability separately.
5. **App/extension coordination**: use `NETunnelProviderManager` and provider messages for start/stop/status/configuration. Use an App Group only for data that must be shared; define ownership and locking for core data, logs, accounts and local API credentials. Never put signing keys or user secrets in the repository.
6. **Build and signing**: add macOS CI for simulator compilation first, then device/archive workflows. A simulator build does not prove a device-installable VPN. A device build needs the Network Extension capability, provisioning profiles and matching entitlements; distribution generally needs Apple Developer Program signing.

## Android features and iOS parity

| Existing behavior | iOS assessment |
| --- | --- |
| Shared Flutter screens, localization, account/server/settings UI | Reusable in principle; audit every platform-specific call and plugin before enabling iOS. |
| Go daemon and dashboard API | Candidate for reuse through an iOS framework; compile/link/runtime verification is still required. |
| Device-wide VPN | Requires the Packet Tunnel extension and a new packetFlow adapter. |
| Android per-app allow/bypass lists | No direct equivalent for ordinary consumer iOS VPN apps. Do not promise Android-style per-app selection. |
| Android foreground notification, Quick Settings tile and home-screen widget | Must be replaced with iOS VPN status/connection controls; Android UI affordances do not port. |
| Network-change handling | Reimplement using Network Extension lifecycle/path monitoring and test Wi-Fi/cellular transitions. |
| WARP engine | Verify whether its native binary and dependencies can be built and licensed for iOS; treat as unavailable until proven. |
| Proxy-only mode and local proxy exposure | Requires a separate product decision and platform review; it is not the same as a device-wide Packet Tunnel. |

## Milestones

- [x] Inspect the Flutter entry point, Android VPN service, Go mobile entry points, dashboard API, and macOS TUN implementation.
- [x] Confirm the successful CI run's Dart analysis and unsigned simulator build; both passed. The generated Flutter iOS Runner target is currently created in CI rather than committed.
- [x] Build and upload the Go iOS XCFramework in CI.
- [x] Inspect the vendored hev packet I/O API and document a candidate packetFlow/socket-pair bridge in `IOS-PACKET-FLOW-BRIDGE.md`.
- [ ] Commit a reproducible iOS Runner host project and verify a clean checkout can build it without relying on an ephemeral generated target.
- [ ] Add the Packet Tunnel extension target, entitlements, provider configuration, and a lifecycle-only smoke test.
- [ ] Implement a packetFlow data plane and test DNS/TCP/UDP behavior before connecting it to the production core.
- [ ] Build the complete hev/lwIP/yaml native library for iOS and verify the proposed socket-pair packet adapter.
- [ ] Integrate the Go XCFramework and start/stop the daemon safely in the extension process.
- [ ] Connect Flutter controls and status to `NETunnelProviderManager`; persist configuration safely.
- [ ] Add simulator CI and documented signing inputs; then test on a physical iPhone.
- [ ] Publish a feature compatibility matrix based on tests, not assumptions.

## Acceptance criteria

A successful Flutter simulator build is only a UI milestone. The port is not considered a working VPN until a signed device build can install the Packet Tunnel, establish and stop the tunnel reliably, resolve DNS through the intended route, carry supported TCP and UDP traffic, survive app backgrounding and network changes, and expose accurate connection/error status to the Flutter UI.
