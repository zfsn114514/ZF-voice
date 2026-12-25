//go:build windows

package ipc

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	DefaultPipeName     = `\\.\pipe\ZFVoiceHost.Mgmt.v1`
	pipeSDDL            = "D:P(A;;GA;;;SY)(A;;GA;;;BA)"
	pipeMaxInstances    = 64
	pipeBufferBytes     = 65536
	localAuthMethodName = "windows-token"
	pipeSyncOpenTimeout = 5 * time.Second
)

var (
	advapi32DLL                    = windows.NewLazySystemDLL("advapi32.dll")
	procImpersonateNamedPipeClient = advapi32DLL.NewProc("ImpersonateNamedPipeClient")
)

func DefaultEndpoint() string {
	return DefaultPipeName
}

// ValidateEndpoint validates the platform-specific local IPC endpoint string.
func ValidateEndpoint(endpoint string) error {
	return ValidatePipeName(endpoint)
}

// ValidatePipeName restricts endpoints to single-level local pipe names.
func ValidatePipeName(endpoint string) error {
	if !strings.HasPrefix(endpoint, `\\.\pipe\`) {
		return errors.New("pipe endpoint must start with \\\\.\\pipe\\")
	}
	name := strings.TrimPrefix(endpoint, `\\.\pipe\`)
	if len(name) == 0 || len(name) > 180 {
		return errors.New("pipe name length is invalid")
	}
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case r == '.' || r == '_' || r == '-':
		default:
			return errors.New("pipe name contains disallowed characters")
		}
	}
	return nil
}

type pipeListener struct {
	endpoint      string
	sd            *windows.SECURITY_DESCRIPTOR
	mu            sync.Mutex
	closed        bool
	nextHandle    windows.Handle
	pendingHandle windows.Handle
}

// Listen creates a Windows named pipe restricted by a protected DACL to
// LocalSystem and Builtin Administrators only. It also rejects remote SMB
// clients (PIPE_REJECT_REMOTE_CLIENTS) and refuses pre-existing pipe names
// (FILE_FLAG_FIRST_PIPE_INSTANCE) to prevent pipe squatting.
func Listen(endpoint string) (Listener, error) {
	if err := ValidatePipeName(endpoint); err != nil {
		return nil, err
	}
	if err := procImpersonateNamedPipeClient.Find(); err != nil {
		return nil, err
	}
	sd, err := windows.SecurityDescriptorFromString(pipeSDDL)
	if err != nil {
		return nil, err
	}
	l := &pipeListener{endpoint: endpoint, sd: sd}
	h, err := l.createInstance(true)
	if err != nil {
		return nil, err
	}
	l.nextHandle = h
	return l, nil
}

func (l *pipeListener) Endpoint() string { return l.endpoint }

func (l *pipeListener) createInstance(first bool) (windows.Handle, error) {
	flags := uint32(windows.PIPE_ACCESS_DUPLEX)
	if first {
		flags |= windows.FILE_FLAG_FIRST_PIPE_INSTANCE
	}
	mode := uint32(windows.PIPE_TYPE_BYTE | windows.PIPE_READMODE_BYTE | windows.PIPE_WAIT | windows.PIPE_REJECT_REMOTE_CLIENTS)
	namePtr, err := windows.UTF16PtrFromString(l.endpoint)
	if err != nil {
		return 0, err
	}
	sa := &windows.SecurityAttributes{
		Length:             uint32(unsafe.Sizeof(windows.SecurityAttributes{})),
		SecurityDescriptor: l.sd,
	}
	h, err := windows.CreateNamedPipe(namePtr, flags, mode, pipeMaxInstances, pipeBufferBytes, pipeBufferBytes, 0, sa)
	runtime.KeepAlive(sa)
	runtime.KeepAlive(l.sd)
	if err != nil {
		return 0, err
	}
	return h, nil
}

func (l *pipeListener) Accept() (io.ReadWriteCloser, PeerIdentity, error) {
	for {
		l.mu.Lock()
		if l.closed {
			l.mu.Unlock()
			return nil, PeerIdentity{}, net.ErrClosed
		}
		h := l.nextHandle
		if h == 0 {
			var err error
			h, err = l.createInstance(false)
			if err != nil {
				l.mu.Unlock()
				return nil, PeerIdentity{}, err
			}
		}
		l.nextHandle = 0
		l.pendingHandle = h
		l.mu.Unlock()

		connectErr := windows.ConnectNamedPipe(h, nil)
		connected := connectErr == nil || errors.Is(connectErr, windows.ERROR_PIPE_CONNECTED)

		l.mu.Lock()
		l.pendingHandle = 0
		wasClosed := l.closed
		l.mu.Unlock()

		if !connected {
			_ = windows.DisconnectNamedPipe(h)
			_ = windows.CloseHandle(h)
			if wasClosed {
				return nil, PeerIdentity{}, net.ErrClosed
			}
			// Client vanished before accept (e.g., ERROR_NO_DATA): keep serving.
			continue
		}
		if wasClosed {
			_ = windows.DisconnectNamedPipe(h)
			_ = windows.CloseHandle(h)
			return nil, PeerIdentity{}, net.ErrClosed
		}

		// Token inspection happens lazily in ResolvePeer after hello is read.
		peer := PeerIdentity{AuthMethod: localAuthMethodName}
		stream := newPipeStream(h, true)

		// Pre-create the next listening instance before returning so new clients
		// never observe an empty pipe namespace between accepts.
		nextH, nextErr := l.createInstance(false)
		l.mu.Lock()
		if l.closed {
			l.mu.Unlock()
			if nextH != 0 {
				_ = windows.CloseHandle(nextH)
			}
			_ = stream.Close()
			return nil, PeerIdentity{}, net.ErrClosed
		}
		if nextErr != nil {
			l.mu.Unlock()
			_ = stream.Close()
			return nil, PeerIdentity{}, nextErr
		}
		l.nextHandle = nextH
		l.mu.Unlock()
		return stream, peer, nil
	}
}

func (l *pipeListener) Close() error {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return nil
	}
	l.closed = true
	pending := l.pendingHandle
	next := l.nextHandle
	l.nextHandle = 0
	l.mu.Unlock()

	// Close any idle pre-created listening instance we own.
	if next != 0 {
		_ = windows.CloseHandle(next)
	}
	// pending is owned by Accept(); unblock ConnectNamedPipe without closing the
	// handle underneath it (avoiding handle-reuse races). CancelIoEx plus a dummy
	// self-connect covers both overlapped-capable and purely synchronous paths.
	if pending != 0 {
		_ = windows.CancelIoEx(pending, nil)
		if namePtr, err := windows.UTF16PtrFromString(l.endpoint); err == nil {
			if ch, cErr := windows.CreateFile(namePtr, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0); cErr == nil {
				_ = windows.CloseHandle(ch)
			}
		}
	}
	return nil
}

type pipeStream struct {
	handle       windows.Handle
	file         *os.File
	isServer     bool
	closeOnce    sync.Once
	closeErr     error
	peerOnce     sync.Once
	resolvedPeer PeerIdentity
}

func newPipeStream(h windows.Handle, isServer bool) *pipeStream {
	return &pipeStream{
		handle:   h,
		file:     os.NewFile(uintptr(h), "zfvoice-pipe"),
		isServer: isServer,
	}
}

func (s *pipeStream) Read(p []byte) (int, error) {
	n, err := s.file.Read(p)
	if err != nil && errors.Is(err, syscall.ERROR_BROKEN_PIPE) {
		return n, io.EOF
	}
	return n, err
}

func (s *pipeStream) Write(p []byte) (int, error) {
	return s.file.Write(p)
}

func (s *pipeStream) Close() error {
	s.closeOnce.Do(func() {
		// Cancel pending synchronous ReadFile/WriteFile first so CloseHandle does
		// not block behind Windows' per-file-object synchronous IO lock.
		_ = windows.CancelIoEx(s.handle, nil)
		if s.isServer {
			_ = windows.DisconnectNamedPipe(s.handle)
		}
		s.closeErr = s.file.Close()
	})
	return s.closeErr
}

func (s *pipeStream) ResolvePeer() PeerIdentity {
	s.peerOnce.Do(func() {
		if s.isServer {
			s.resolvedPeer = inspectPipeClient(s.handle)
		} else {
			s.resolvedPeer = PeerIdentity{AuthMethod: localAuthMethodName}
		}
	})
	return s.resolvedPeer
}

func impersonateNamedPipeClient(h windows.Handle) error {
	r1, _, e1 := syscall.Syscall(procImpersonateNamedPipeClient.Addr(), 1, uintptr(h), 0, 0)
	if r1 == 0 {
		if e1 != 0 {
			return e1
		}
		return syscall.ERROR_ACCESS_DENIED
	}
	return nil
}

// inspectPipeClient verifies the client token via impersonation on a locked OS
// thread. It never falls back to the server process token.
func inspectPipeClient(h windows.Handle) PeerIdentity {
	peer := PeerIdentity{AuthMethod: localAuthMethodName}

	var pid uint32
	if err := windows.GetNamedPipeClientProcessId(h, &pid); err == nil {
		peer.PID = pid
		peer.ImagePath = processImageName(pid)
	}

	runtime.LockOSThread()
	defer func() {
		_ = windows.RevertToSelf()
		runtime.UnlockOSThread()
	}()

	// Clients using SECURITY_ANONYMOUS or SECURITY_IDENTIFICATION (or SQOS flags
	// that prevent impersonation) cause ImpersonateNamedPipeClient to fail; peer
	// then retains zero privilege flags and is rejected by LocalAdminPolicy.
	if err := impersonateNamedPipeClient(h); err != nil {
		return peer
	}

	var tok windows.Token
	// openAsSelf MUST be false: otherwise we would open LocalSystem's own token.
	if err := windows.OpenThreadToken(windows.CurrentThread(), windows.TOKEN_QUERY, false, &tok); err != nil {
		return peer
	}
	defer tok.Close()

	// Reject SecurityAnonymous / SecurityIdentification: only tokens that can
	// actually be impersonated (SecurityImpersonation or Delegation) are eligible.
	var impLevel, impOut uint32
	if err := windows.GetTokenInformation(tok, windows.TokenImpersonationLevel, (*byte)(unsafe.Pointer(&impLevel)), 4, &impOut); err != nil || impLevel < uint32(windows.SecurityImpersonation) {
		return PeerIdentity{PID: peer.PID, ImagePath: peer.ImagePath, AuthMethod: "windows-insufficient-impersonation-level"}
	}

	u, err := tok.GetTokenUser()
	if err != nil || u == nil || u.User.Sid == nil {
		return peer
	}
	peer.UserSID = u.User.Sid.String()
	peer.IsSystem = peer.UserSID == LocalSystemSID

	isAdminGroup := false
	adminSID, sidErr := windows.StringToSid(BuiltinAdminsSID)
	if sidErr == nil && adminSID != nil {
		if groups, gErr := tok.GetTokenGroups(); gErr == nil && groups != nil {
			for _, g := range groups.AllGroups() {
				if g.Sid != nil && g.Sid.Equals(adminSID) {
					// Deny-only group (UAC filtered token) is explicitly NOT an admin.
					if g.Attributes&windows.SE_GROUP_USE_FOR_DENY_ONLY == 0 && g.Attributes&windows.SE_GROUP_ENABLED != 0 {
						isAdminGroup = true
					}
				}
			}
		}
	}
	peer.IsAdmin = isAdminGroup

	// TOKEN_ELEVATION_TYPE: 1=Default (UAC off / non-split), 2=Full, 3=Limited.
	var elevType uint32 = 1
	var outLen uint32
	if err := windows.GetTokenInformation(tok, windows.TokenElevationType, (*byte)(unsafe.Pointer(&elevType)), 4, &outLen); err != nil {
		elevType = 1
	}
	peer.Elevated = tok.IsElevated() || peer.IsSystem || (isAdminGroup && elevType != 3)
	return peer
}

func processImageName(pid uint32) string {
	if pid == 0 {
		return ""
	}
	ph, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return ""
	}
	defer windows.CloseHandle(ph)
	buf := make([]uint16, windows.MAX_PATH)
	size := uint32(len(buf))
	if err := windows.QueryFullProcessImageName(ph, 0, &buf[0], &size); err != nil {
		return ""
	}
	return windows.UTF16ToString(buf[:size])
}

// DialStream opens a raw authenticated-capable named pipe stream, retrying on
// ERROR_PIPE_BUSY until ctx or a default 5s timeout expires.
func DialStream(ctx context.Context, endpoint string) (io.ReadWriteCloser, error) {
	if err := ValidatePipeName(endpoint); err != nil {
		return nil, err
	}
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, pipeSyncOpenTimeout)
		defer cancel()
	}
	namePtr, err := windows.UTF16PtrFromString(endpoint)
	if err != nil {
		return nil, err
	}
	for {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		h, cErr := windows.CreateFile(namePtr, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
		if cErr == nil {
			mode := uint32(windows.PIPE_READMODE_BYTE)
			_ = windows.SetNamedPipeHandleState(h, &mode, nil, nil)
			return newPipeStream(h, false), nil
		}
		if !errors.Is(cErr, windows.ERROR_PIPE_BUSY) && !errors.Is(cErr, windows.ERROR_FILE_NOT_FOUND) {
			return nil, cErr
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(25 * time.Millisecond):
		}
	}
}
