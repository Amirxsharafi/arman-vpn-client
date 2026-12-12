# iOS packet-flow bridge investigation

This note records the packet-adapter design found by inspecting the vendored
`hev-socks5-tunnel` source. It is an implementation guide, not a claim that
the iOS tunnel is already working.

## Important source-level findings

- The vendored hev library already exports
  `hev_socks5_tunnel_main_from_str(config, length, tun_fd)`. It runs the
  userspace TCP/IP stack and SOCKS5 relay against a caller-owned file descriptor.
- `hev_socks5_tunnel_main_from_file` is also available, but an in-memory
  configuration is preferable in an extension so credentials do not need to
  be copied into an extra temporary YAML file.
- The library's macOS tunnel header selects `HEV_TUNNEL_GENERIC_HEAD`.
  For that mode, each packet read from the supplied descriptor has a 32-bit
  address-family prefix followed by the raw IP packet. Writes use the same
  prefix plus the packet. IPv4 and IPv6 are identified by AF_INET and AF_INET6
  in network byte order.
- The macOS tunnel implementation itself creates a macOS utun socket only
  when `TARGET_OS_OSX` is true. On iOS, its local `hev_tunnel_open`
  implementation is a stub that returns descriptor `0`, not a useful tunnel.
  Therefore the iOS extension must always pass a valid external descriptor
  (`tun_fd >= 0`) to the public entry point; it must never let hev create its
  own tunnel or fall back to `tun_fd = -1`.
- The vendored `hev-task-system` already contains an Apple build script with
  iPhoneOS arm64 and iPhone simulator targets. This is a useful starting
  point, but it only builds that dependency; it does not build the complete
  hev/lwIP/yaml library or create an iOS extension.

## Current implementation checkpoint (2026-12-12)\n\n- Added `app/ios/PacketTunnel/HevPacketFlowBridge.swift` as the first Swift adapter implementation. It creates an AF_UNIX/SOCK_DGRAM socket pair, frames packets with the four-byte address-family prefix, runs the blocking Hev entry point away from the DispatchSource queue, and uses a nonblocking Swift-side descriptor for packet draining. This is a source-level prototype only: it is not yet part of an Xcode Packet Tunnel target and has not been compiled or exercised on an iPhone.\n- Updated `build-ios.sh` to publish `hev-main.h` as `HevSocks5Tunnel.h` with a framework module map, so Swift can import the stable C entry points once the framework is linked. The updated XCFramework packaging is awaiting CI validation.\n\n## Proposed data plane

Use a Unix datagram socket pair owned by the Packet Tunnel extension. A new
`build-ios.sh` script now attempts to compile the complete vendored hev,
lwIP, yaml and task-system sources into device and simulator static libraries
and package them as `HevSocks5Tunnel.xcframework`; the GitHub Actions workflow
runs this build and uploads the result. The first run is queued, so the script
is not yet validated.

1. Create a nonblocking `AF_UNIX / SOCK_DGRAM` socket pair in the extension.
2. Pass one endpoint to `hev_socks5_tunnel_main_from_str` as `tun_fd`.
   The hev runner executes on a dedicated background thread and blocks until
   `hev_socks5_tunnel_quit` is called. Since `tun_fd` is externally supplied,
   hev's `tunnel_fini` does not close it; the Swift owner closes both socket
   descriptors after the runner has fully returned.
3. Keep the other endpoint in the Swift provider. Read IP packets from
   `NEPacketTunnelFlow.readPackets`; for each packet, prepend the four-byte
   address-family value and send one datagram to hev.
4. Read datagrams emitted by hev from the other endpoint. Validate the
   four-byte family prefix, strip it, then call
   `NEPacketTunnelFlow.writePackets` with the raw IP packet and matching
   protocol number.
5. On stop, stop accepting packetFlow reads, signal hev to quit, wait for the
   runner thread to finish, close both descriptors, and only then stop the Go
   core's SOCKS5 listener.

This avoids pretending that an iOS `NEPacketTunnelFlow` is a TUN file
descriptor. The socket pair is an explicit packet transport adapter between
the two APIs.

## Required verification before enabling it

- Build the complete hev library as an iOS arm64 static library/XCFramework,
  including lwIP, yaml and hev-task-system, with the iOS target conditionals
  checked. Do not reuse Android NDK build flags blindly.
- Confirm the datagram socket transport is compatible with hev's
  `readv/writev` and task-system polling on iOS. Test datagram boundaries,
  partial/oversized packets, EAGAIN handling, shutdown wakeups and descriptor
  ownership.
- Confirm the family prefix uses the expected byte order and the
  `NEPacketTunnelFlow` protocol identifiers are translated correctly.
- Start the Go core inside the extension process, obtain its authenticated
  SOCKS5 TUN listener settings, and ensure the extension and Flutter app share
  only the minimum required state through an App Group.
- Exercise IPv4 and IPv6 DNS, TCP, UDP, MTU/fragmentation, network changes,
  extension memory pressure and repeated start/stop cycles on a real device.

## Security and lifecycle constraints

- Keep the SOCKS5 username/password in process memory and do not log them.
- Use an App Group container for persistent core data only if the app and
  extension genuinely need the same files; define a single process owner and
  locking strategy.
- The Packet Tunnel extension must fail closed if the core or packet adapter
  cannot start. It must never report a connected VPN while dropping packets.
- A simulator compile does not prove that the Network Extension entitlement,
  provisioning profile or device installation is valid.
