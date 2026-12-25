package ipc

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"runtime"
	"strings"
	"sync"
	"time"
)

// ActionHandler executes one authorized management action.
type ActionHandler func(ctx context.Context, peer PeerIdentity, params json.RawMessage) (any, error)

// ActionSpec describes a registered management action and its requirements.
type ActionSpec struct {
	Handler      ActionHandler
	RequireAdmin bool
	Description  string
}

// ServerConfig controls IPC server timeouts, authorization and limits.
type ServerConfig struct {
	Version          string
	ServiceMode      string
	Authorizer       Authorizer
	HandshakeTimeout time.Duration
	IdleTimeout      time.Duration
	RequestTimeout   time.Duration
	ClockSkew        time.Duration
	MaxConnections   int
}

// Listener yields connected byte streams together with OS-verified peer identity.
// Transports that can only inspect the OS token after reading client bytes (such
// as Windows named pipes) may return a placeholder PeerIdentity and attach an
// implementation of peerResolver to the returned stream.
type Listener interface {
	Accept() (io.ReadWriteCloser, PeerIdentity, error)
	Close() error
	Endpoint() string
}

// Server serves the authenticated local management IPC protocol.
type Server struct {
	cfg     ServerConfig
	mu      sync.RWMutex
	actions map[string]ActionSpec
	started time.Time
}

func NewServer(cfg ServerConfig) *Server {
	if cfg.Authorizer == nil {
		cfg.Authorizer = LocalAdminPolicy()
	}
	if cfg.HandshakeTimeout <= 0 {
		cfg.HandshakeTimeout = 5 * time.Second
	}
	if cfg.IdleTimeout <= 0 {
		cfg.IdleTimeout = 5 * time.Minute
	}
	if cfg.RequestTimeout <= 0 {
		cfg.RequestTimeout = 10 * time.Second
	}
	if cfg.ClockSkew <= 0 {
		cfg.ClockSkew = 30 * time.Second
	}
	if cfg.MaxConnections <= 0 {
		cfg.MaxConnections = 32
	}
	if cfg.ServiceMode == "" {
		cfg.ServiceMode = "console"
	}

	s := &Server{
		cfg:     cfg,
		actions: make(map[string]ActionSpec),
		started: time.Now().UTC(),
	}
	s.actions["ping"] = ActionSpec{
		Description: "Authenticated liveness check",
		Handler: func(ctx context.Context, peer PeerIdentity, params json.RawMessage) (any, error) {
			return map[string]any{
				"pong":        true,
				"server_time": time.Now().UTC().Format(time.RFC3339Nano),
			}, nil
		},
	}
	s.actions["host.info"] = ActionSpec{
		Description: "Host version, runtime mode and protocol metadata (no secrets)",
		Handler: func(ctx context.Context, peer PeerIdentity, params json.RawMessage) (any, error) {
			return map[string]any{
				"version":          s.cfg.Version,
				"os":               runtime.GOOS,
				"arch":             runtime.GOARCH,
				"service_mode":     s.cfg.ServiceMode,
				"protocol_version": ProtocolVersion,
				"started_at":       s.started.Format(time.RFC3339Nano),
				"uptime_seconds":   int64(time.Since(s.started).Seconds()),
			}, nil
		},
	}
	return s
}

func (s *Server) RegisterAction(name string, spec ActionSpec) error {
	if !validActionName(name) {
		return errors.New("invalid action name")
	}
	if spec.Handler == nil {
		return errors.New("action handler is nil")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, exists := s.actions[name]; exists {
		return errors.New("action already registered: " + name)
	}
	s.actions[name] = spec
	return nil
}

func validActionName(name string) bool {
	if len(name) == 0 || len(name) > 64 {
		return false
	}
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= '0' && r <= '9':
		case r == '.' || r == '_' || r == '-':
		default:
			return false
		}
	}
	return true
}

type acceptEvent struct {
	stream io.ReadWriteCloser
	peer   PeerIdentity
	err    error
}

func (s *Server) Serve(ctx context.Context, l Listener) error {
	if l == nil {
		return errors.New("IPC listener is nil")
	}
	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	accepted := make(chan acceptEvent, 8)
	go func() {
		for {
			stream, peer, err := l.Accept()
			select {
			case accepted <- acceptEvent{stream: stream, peer: peer, err: err}:
			case <-runCtx.Done():
				if stream != nil {
					_ = stream.Close()
				}
				return
			}
			if err != nil {
				return
			}
		}
	}()

	var (
		mu     sync.Mutex
		active = make(map[io.ReadWriteCloser]struct{})
		wg     sync.WaitGroup
	)
	sem := make(chan struct{}, s.cfg.MaxConnections)

	shutdown := func() {
		cancel()
		_ = l.Close()
		mu.Lock()
		for st := range active {
			_ = st.Close()
		}
		mu.Unlock()
		wg.Wait()
	}

	for {
		select {
		case <-ctx.Done():
			shutdown()
			return nil
		case ev := <-accepted:
			if ev.err != nil {
				shutdown()
				if errors.Is(ev.err, net.ErrClosed) || errors.Is(ev.err, os.ErrClosed) || runCtx.Err() != nil {
					return nil
				}
				return ev.err
			}
			select {
			case sem <- struct{}{}:
			default:
				// Over capacity: reject without consuming a worker slot.
				_ = writeFrame(ev.stream, apiResponse{Version: ProtocolVersion, Type: "response", OK: false, Error: newError(ErrRateLimited, "too many concurrent management connections")})
				_ = ev.stream.Close()
				continue
			}
			mu.Lock()
			active[ev.stream] = struct{}{}
			mu.Unlock()
			wg.Add(1)
			go func(st io.ReadWriteCloser, p PeerIdentity) {
				defer wg.Done()
				defer func() {
					mu.Lock()
					delete(active, st)
					mu.Unlock()
					<-sem
				}()
				s.serveStream(runCtx, st, p)
			}(ev.stream, ev.peer)
		}
	}
}

type peerResolver interface {
	ResolvePeer() PeerIdentity
}

func (s *Server) serveStream(ctx context.Context, stream io.ReadWriteCloser, peer PeerIdentity) {
	connCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	var closeOnce sync.Once
	closeStream := func() {
		closeOnce.Do(func() { _ = stream.Close() })
	}
	defer closeStream()

	// Close stream whenever connCtx is cancelled (server shutdown or parent stop).
	go func() {
		<-connCtx.Done()
		closeStream()
	}()

	// Phase 1: hello / version negotiation within HandshakeTimeout.
	rawHello, err := s.readWithTimeout(connCtx, stream, s.cfg.HandshakeTimeout, closeStream)
	if err != nil {
		return
	}
	var hr helloRequest
	if err := decodeStrict(rawHello, &hr); err != nil || hr.Type != "hello" {
		_ = writeFrame(stream, helloResponse{Version: ProtocolVersion, Type: "hello", OK: false, MinVersion: MinProtocolVersion, MaxVersion: MaxProtocolVersion, ServerTime: time.Now().UTC().Format(time.RFC3339Nano), Error: newError(ErrBadRequest, "invalid hello frame")})
		return
	}
	if hr.Version < MinProtocolVersion || hr.Version > MaxProtocolVersion {
		_ = writeFrame(stream, helloResponse{Version: ProtocolVersion, Type: "hello", OK: false, MinVersion: MinProtocolVersion, MaxVersion: MaxProtocolVersion, ServerTime: time.Now().UTC().Format(time.RFC3339Nano), Error: newError(ErrUnsupportedVersion, "unsupported protocol version")})
		return
	}
	if !validClientName(hr.Client) || !validTokenString(hr.Nonce, 16, 128) {
		_ = writeFrame(stream, helloResponse{Version: ProtocolVersion, Type: "hello", OK: false, MinVersion: MinProtocolVersion, MaxVersion: MaxProtocolVersion, ServerTime: time.Now().UTC().Format(time.RFC3339Nano), Error: newError(ErrBadRequest, "invalid client name or nonce")})
		return
	}
	// Windows named pipe impersonation only succeeds after reading bytes from
	// that pipe (otherwise Win32 error 1368 ERROR_CANNOT_IMPERSONATE). Resolve
	// OS-verified identity now, on this exact stream, before Authorizer runs.
	if pr, ok := stream.(peerResolver); ok {
		peer = pr.ResolvePeer()
	}
	if err := s.cfg.Authorizer(peer); err != nil {
		_ = writeFrame(stream, helloResponse{Version: ProtocolVersion, Type: "hello", OK: false, MinVersion: MinProtocolVersion, MaxVersion: MaxProtocolVersion, ServerTime: time.Now().UTC().Format(time.RFC3339Nano), Error: newError(ErrForbidden, "principal is not authorized for local management")})
		return
	}

	sessionID, err := randomHex(32)
	if err != nil {
		return
	}
	serverNonce, err := randomHex(16)
	if err != nil {
		return
	}
	p := peer
	helloOK := helloResponse{
		Version:     ProtocolVersion,
		Type:        "hello",
		OK:          true,
		Session:     sessionID,
		ServerNonce: serverNonce,
		ClientNonce: hr.Nonce,
		ServerTime:  time.Now().UTC().Format(time.RFC3339Nano),
		MinVersion:  MinProtocolVersion,
		MaxVersion:  MaxProtocolVersion,
		Peer:        &p,
	}
	if err := writeFrame(stream, helloOK); err != nil {
		return
	}

	// Phase 2: authenticated request loop. Sequence numbers and request IDs are
	// tracked per connection; security violations close the connection fail-closed.
	var (
		lastSeq uint64
		seenIDs = make(map[string]struct{}, 128)
		idRing  [128]string
		ringIdx int
	)
	for {
		raw, err := s.readWithTimeout(connCtx, stream, s.cfg.IdleTimeout, closeStream)
		if err != nil {
			return
		}
		var req apiRequest
		if err := decodeStrict(raw, &req); err != nil {
			_ = writeFrame(stream, apiResponse{Version: ProtocolVersion, Type: "response", OK: false, Error: newError(ErrBadRequest, "malformed request frame")})
			return
		}
		sendErr := func(code, msg string) bool {
			err := writeFrame(stream, apiResponse{Version: ProtocolVersion, Type: "response", ID: req.ID, OK: false, Error: newError(code, msg)})
			return err == nil
		}

		if req.Version != ProtocolVersion {
			sendErr(ErrUnsupportedVersion, "unsupported request protocol version")
			return
		}
		if req.Type != "request" {
			sendErr(ErrBadRequest, "unexpected message type")
			return
		}
		if len(req.Session) != len(sessionID) || subtle.ConstantTimeCompare([]byte(req.Session), []byte(sessionID)) != 1 {
			sendErr(ErrUnauthorized, "invalid or stale session credential")
			return
		}
		ts, tsErr := time.Parse(time.RFC3339Nano, req.Timestamp)
		if tsErr != nil {
			sendErr(ErrBadRequest, "invalid timestamp")
			return
		}
		delta := time.Since(ts)
		if delta > s.cfg.ClockSkew || delta < -s.cfg.ClockSkew {
			sendErr(ErrExpired, "request timestamp is outside allowed freshness window")
			return
		}
		if req.ID == "" || len(req.ID) > 128 {
			sendErr(ErrBadRequest, "invalid request id")
			return
		}
		if _, dup := seenIDs[req.ID]; dup {
			sendErr(ErrReplay, "duplicate request id")
			return
		}
		if req.Seq <= lastSeq {
			sendErr(ErrReplay, "non-increasing sequence number")
			return
		}
		if req.Seq != lastSeq+1 {
			sendErr(ErrBadRequest, "sequence number gap")
			return
		}

		// Commit sequence and request ID before executing: at-most-once per seq.
		lastSeq = req.Seq
		if len(idRing) > 0 {
			if old := idRing[ringIdx]; old != "" {
				delete(seenIDs, old)
			}
			idRing[ringIdx] = req.ID
			seenIDs[req.ID] = struct{}{}
			ringIdx = (ringIdx + 1) % len(idRing)
		}

		s.mu.RLock()
		spec, found := s.actions[req.Action]
		s.mu.RUnlock()
		if !found {
			if err := writeFrame(stream, apiResponse{Version: ProtocolVersion, Type: "response", ID: req.ID, OK: false, Error: newError(ErrUnknownAction, "unknown action")}); err != nil {
				return
			}
			continue
		}
		if spec.RequireAdmin && !isAdminPrincipal(peer) {
			if err := writeFrame(stream, apiResponse{Version: ProtocolVersion, Type: "response", ID: req.ID, OK: false, Error: newError(ErrForbidden, "action requires administrator privileges")}); err != nil {
				return
			}
			continue
		}

		result, callErr := s.runAction(connCtx, spec, peer, req.Params)
		if connCtx.Err() != nil {
			return
		}
		resp := apiResponse{Version: ProtocolVersion, Type: "response", ID: req.ID, OK: callErr == nil}
		if callErr != nil {
			var ipcErr *Error
			if errors.As(callErr, &ipcErr) {
				resp.Error = ipcErr
			} else {
				resp.Error = newError(ErrHandler, "management action failed")
			}
		} else {
			payload, mErr := json.Marshal(result)
			if mErr != nil || len(payload) > MaxMessageBytes {
				resp.OK = false
				resp.Error = newError(ErrHandler, "failed to encode action result")
			} else {
				resp.Result = payload
			}
		}
		if err := writeFrame(stream, resp); err != nil {
			return
		}
	}
}

func (s *Server) runAction(ctx context.Context, spec ActionSpec, peer PeerIdentity, params json.RawMessage) (any, error) {
	actionCtx, cancel := context.WithTimeout(ctx, s.cfg.RequestTimeout)
	defer cancel()
	type outcome struct {
		v   any
		err error
	}
	ch := make(chan outcome, 1)
	go func() {
		defer func() {
			if r := recover(); r != nil {
				ch <- outcome{err: errors.New("action panicked")}
			}
		}()
		v, err := spec.Handler(actionCtx, peer, params)
		ch <- outcome{v: v, err: err}
	}()
	select {
	case o := <-ch:
		return o.v, o.err
	case <-actionCtx.Done():
		return nil, newError(ErrTimeout, "action timed out")
	}
}

func (s *Server) readWithTimeout(ctx context.Context, stream io.ReadWriteCloser, timeout time.Duration, closeStream func()) ([]byte, error) {
	type result struct {
		data []byte
		err  error
	}
	ch := make(chan result, 1)
	go func() {
		b, err := readFrame(stream)
		ch <- result{data: b, err: err}
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case r := <-ch:
		return r.data, r.err
	case <-timer.C:
		closeStream()
		<-ch
		return nil, newError(ErrTimeout, "read timed out")
	case <-ctx.Done():
		closeStream()
		<-ch
		return nil, ctx.Err()
	}
}

func validClientName(name string) bool {
	if len(name) == 0 || len(name) > 64 {
		return false
	}
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z':
		case r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9':
		case strings.ContainsRune("._-", r):
		default:
			return false
		}
	}
	return true
}

func validTokenString(s string, minLen, maxLen int) bool {
	if len(s) < minLen || len(s) > maxLen {
		return false
	}
	for _, r := range s {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')) {
			return false
		}
	}
	return true
}
