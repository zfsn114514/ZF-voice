//go:build !windows && !linux

package ipc

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

func DefaultEndpoint() string {
	return filepath.Join(os.TempDir(), "zfvoice-host-dev.sock")
}

// ValidateEndpoint validates a development Unix socket path.
func ValidateEndpoint(endpoint string) error {
	if endpoint == "" || len(endpoint) >= 100 || !filepath.IsAbs(endpoint) {
		return errors.New("unix socket path must be absolute and under 100 bytes")
	}
	if strings.ContainsRune(endpoint, 0) {
		return errors.New("unix socket path contains NUL byte")
	}
	return nil
}

// Listen on non-Windows/non-Linux is a development-only Unix socket fallback.
func Listen(endpoint string) (Listener, error) {
	if endpoint == "" || len(endpoint) >= 100 {
		return nil, errors.New("unix socket path length is invalid")
	}
	if err := os.MkdirAll(filepath.Dir(endpoint), 0o700); err != nil {
		return nil, err
	}
	if info, err := os.Lstat(endpoint); err == nil {
		if info.Mode()&os.ModeSocket == 0 || info.Mode()&os.ModeSymlink != 0 {
			return nil, errors.New("refusing to replace non-socket path at IPC endpoint")
		}
		probe, dialErr := net.DialTimeout("unix", endpoint, 300*time.Millisecond)
		if dialErr == nil {
			_ = probe.Close()
			return nil, errors.New("IPC socket endpoint is already served by an active listener")
		}
		_ = os.Remove(endpoint)
	}
	ln, err := net.Listen("unix", endpoint)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(endpoint, 0o600); err != nil {
		_ = ln.Close()
		return nil, err
	}
	return &otherUnixListener{ln: ln.(*net.UnixListener), endpoint: endpoint}, nil
}

type otherUnixListener struct {
	ln       *net.UnixListener
	endpoint string
	mu       sync.Mutex
	closed   bool
}

func (l *otherUnixListener) Endpoint() string { return l.endpoint }

func (l *otherUnixListener) Accept() (io.ReadWriteCloser, PeerIdentity, error) {
	c, err := l.ln.Accept()
	if err != nil {
		return nil, PeerIdentity{}, err
	}
	return c, PeerIdentity{AuthMethod: "unix-socket-dev-perm", IsAdmin: true, Elevated: true}, nil
}

func (l *otherUnixListener) Close() error {
	err := l.ln.Close()
	_ = os.Remove(l.endpoint)
	return err
}

func DialStream(ctx context.Context, endpoint string) (io.ReadWriteCloser, error) {
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
	}
	var d net.Dialer
	return d.DialContext(ctx, "unix", endpoint)
}
