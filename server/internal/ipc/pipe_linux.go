//go:build linux

package ipc

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

// DefaultEndpoint is the non-Windows development Unix socket path.
func DefaultEndpoint() string {
	return filepath.Join(os.TempDir(), fmt.Sprintf("zfvoice-host-dev-%d.sock", os.Getuid()))
}

// ValidateEndpoint validates a non-Windows development Unix socket path.
func ValidateEndpoint(endpoint string) error {
	if endpoint == "" || len(endpoint) >= 100 || !filepath.IsAbs(endpoint) {
		return errors.New("unix socket path must be absolute and under 100 bytes")
	}
	if strings.ContainsRune(endpoint, 0) {
		return errors.New("unix socket path contains NUL byte")
	}
	return nil
}

// Listen on Linux provides a development-only Unix domain socket fallback with
// 0600 permissions and SO_PEERCRED identity checks. Production server hosting
// is Windows-only.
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
		// Never unlink a socket that already has a live listener (unlinking a
		// bound Unix socket path lets a second process hijack the endpoint).
		probe, dialErr := net.DialTimeout("unix", endpoint, 300*time.Millisecond)
		if dialErr == nil {
			_ = probe.Close()
			return nil, errors.New("IPC socket endpoint is already served by an active listener")
		}
		if err := os.Remove(endpoint); err != nil {
			return nil, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	ln, err := net.Listen("unix", endpoint)
	if err != nil {
		return nil, err
	}
	uln, ok := ln.(*net.UnixListener)
	if !ok {
		_ = ln.Close()
		return nil, errors.New("expected *net.UnixListener")
	}
	if err := os.Chmod(endpoint, 0o600); err != nil {
		_ = uln.Close()
		_ = os.Remove(endpoint)
		return nil, err
	}
	return &unixListener{ln: uln, endpoint: endpoint, euid: uint32(os.Geteuid())}, nil
}

type unixListener struct {
	ln       *net.UnixListener
	endpoint string
	euid     uint32
	closeMu  sync.Mutex
	closed   bool
}

func (l *unixListener) Endpoint() string { return l.endpoint }

func (l *unixListener) Accept() (io.ReadWriteCloser, PeerIdentity, error) {
	c, err := l.ln.Accept()
	if err != nil {
		return nil, PeerIdentity{}, err
	}
	peer := PeerIdentity{AuthMethod: "unix-peercred-dev"}
	raw, ok := c.(syscall.Conn)
	if ok {
		if sc, sErr := raw.SyscallConn(); sErr == nil {
			var uc *syscall.Ucred
			_ = sc.Control(func(fd uintptr) {
				uc, _ = syscall.GetsockoptUcred(int(fd), syscall.SOL_SOCKET, syscall.SO_PEERCRED)
			})
			if uc != nil {
				peer.UserSID = fmt.Sprintf("uid:%d", uc.Uid)
				peer.PID = uint32(uc.Pid)
				if uc.Uid == 0 {
					peer.IsSystem = true
					peer.Elevated = true
				} else if uint32(uc.Uid) == l.euid {
					// Dev-only parity for non-Windows local development.
					peer.IsAdmin = true
					peer.Elevated = true
				}
			}
		}
	}
	return c, peer, nil
}

func (l *unixListener) Close() error {
	l.closeMu.Lock()
	if l.closed {
		l.closeMu.Unlock()
		return nil
	}
	l.closed = true
	l.closeMu.Unlock()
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
