package config

import (
	"fmt"
	"net"
	"strconv"
	"strings"
)

const defaultListenAddr = "127.0.0.1:17890"

// Config contains non-secret host-service settings.
type Config struct {
	ListenAddr string
}

// Load returns the configured local API address. The host service API is
// loopback-only until authenticated IPC and its privilege boundary are designed.
func Load() (Config, error) {
	addr := strings.TrimSpace(getenv("ZFVOICE_LISTEN_ADDR"))
	if addr == "" {
		addr = defaultListenAddr
	}
	if err := ValidateListenAddr(addr); err != nil {
		return Config{}, err
	}
	return Config{ListenAddr: addr}, nil
}

var getenv = func(key string) string {
	return lookupEnv(key)
}

var lookupEnv = func(key string) string {
	return envLookup(key)
}

var envLookup = func(key string) string {
	return ""
}

// ValidateListenAddr rejects non-loopback binds to prevent accidental exposure
// of the local management API on a LAN or public interface.
func ValidateListenAddr(addr string) error {
	host, portText, err := net.SplitHostPort(addr)
	if err != nil {
		return fmt.Errorf("invalid listen address %q: %w", addr, err)
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port < 1 || port > 65535 {
		return fmt.Errorf("invalid TCP port in listen address %q", addr)
	}
	if strings.EqualFold(host, "localhost") {
		return nil
	}
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("listen address %q is not loopback; public/LAN binding is disabled", addr)
	}
	return nil
}
