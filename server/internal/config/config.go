package config

import (
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

const defaultListenAddr = "127.0.0.1:17890"

// Config contains non-secret host-service settings.
type Config struct {
	ListenAddr string
	// PipeName is the protected local management IPC endpoint (Windows named
	// pipe path, or a Unix domain socket path for non-Windows development).
	PipeName string
	// PublicURL is an optional HTTPS endpoint used to probe public reachability
	// from the host itself. Empty means public reachability is unverified.
	PublicURL string
}

// Load returns validated loopback health-check address and local IPC endpoint.
// Management operations run over PipeName, never over plain loopback HTTP.
func Load() (Config, error) {
	addr := strings.TrimSpace(os.Getenv("ZFVOICE_LISTEN_ADDR"))
	if addr == "" {
		addr = defaultListenAddr
	}
	if err := ValidateListenAddr(addr); err != nil {
		return Config{}, err
	}
	pipeName := strings.TrimSpace(os.Getenv("ZFVOICE_PIPE_NAME"))
	if pipeName == "" {
		pipeName = ipc.DefaultEndpoint()
	}
	if err := ValidatePipeName(pipeName); err != nil {
		return Config{}, err
	}
	return Config{
		ListenAddr: addr,
		PipeName:   pipeName,
		PublicURL:  strings.TrimSpace(os.Getenv("ZFVOICE_PUBLIC_URL")),
	}, nil
}

// ValidatePipeName validates the local IPC endpoint (Windows named pipe name or
// non-Windows development Unix socket path).
func ValidatePipeName(name string) error {
	if err := ipc.ValidateEndpoint(name); err != nil {
		return fmt.Errorf("invalid IPC pipe endpoint %q: %w", name, err)
	}
	return nil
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
	ip := net.ParseIP(host)
	if ip == nil || !ip.IsLoopback() {
		return fmt.Errorf("listen address %q is not loopback; public/LAN binding is disabled", addr)
	}
	return nil
}
