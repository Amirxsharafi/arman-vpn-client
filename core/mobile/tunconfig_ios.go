//go:build ios

package mobile

import (
	"errors"

	"github.com/armanlife/arman-vpn-client/core/internal/service"
)

// TunSocksConfig opens the daemon's authenticated SOCKS5 listener and returns
// the hev configuration as a string. The iOS Packet Tunnel extension uses
// this instead of TunConfig's Android-only temporary YAML file: it supplies
// its own packet-flow file descriptor to hev_socks5_tunnel_main_from_str.
func TunSocksConfig(mtu int32) (string, error) {
	if m := TunMTU(); m > 0 {
		mtu = m
	}

	mu.Lock()
	d := running
	mu.Unlock()
	if d == nil {
		return "", errors.New("the core does not run")
	}

	addr, user, password, err := d.OpenTunListener()
	if err != nil {
		return "", err
	}
	return tun2socksConfig(mtu, addr, user, password)
}

// CloseTunListener closes the authenticated listener created by
// TunSocksConfig after the native hev runner has stopped.
func CloseTunListener() {
	StopTun()
}

// Keep service imported in this iOS-only file's API documentation context;
// gomobile exports only the functions above.
var _ *service.Daemon
