package ipc_test

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

// tcpPeerListener adapts a real loopback TCP socket to ipc.Listener so protocol
// tests exercise real framed I/O while supplying chosen peer identities through
// a FIFO queue consumed in Accept order.
type tcpPeerListener struct {
	ln        net.Listener
	peerQueue chan ipc.PeerIdentity
}

func newTCPPeerListener(t *testing.T) *tcpPeerListener {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	l := &tcpPeerListener{ln: ln, peerQueue: make(chan ipc.PeerIdentity, 256)}
	t.Cleanup(func() { _ = ln.Close() })
	return l
}

func (l *tcpPeerListener) Endpoint() string { return l.ln.Addr().String() }
func (l *tcpPeerListener) Close() error     { return l.ln.Close() }

func (l *tcpPeerListener) Accept() (io.ReadWriteCloser, ipc.PeerIdentity, error) {
	c, err := l.ln.Accept()
	if err != nil {
		return nil, ipc.PeerIdentity{}, err
	}
	return c, <-l.peerQueue, nil
}

func (l *tcpPeerListener) dialRaw(t *testing.T, peer ipc.PeerIdentity) io.ReadWriteCloser {
	t.Helper()
	l.peerQueue <- peer
	c, err := net.DialTimeout("tcp", l.ln.Addr().String(), time.Second)
	if err != nil {
		t.Fatalf("dial loopback: %v", err)
	}
	t.Cleanup(func() { _ = c.Close() })
	return c
}

func startServer(t *testing.T, cfg ipc.ServerConfig, l ipc.Listener) *ipc.Server {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	s := ipc.NewServer(cfg)
	done := make(chan error, 1)
	go func() { done <- s.Serve(ctx, l) }()
	t.Cleanup(func() {
		cancel()
		_ = l.Close()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Errorf("Serve did not return after shutdown")
		}
	})
	return s
}

func writeMsg(t *testing.T, w io.Writer, v any) {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 4+len(b))
	binary.BigEndian.PutUint32(buf[:4], uint32(len(b)))
	copy(buf[4:], b)
	_ = setDeadlineWrite(w, 2*time.Second)
	if _, err := w.Write(buf); err != nil {
		t.Fatalf("write frame: %v", err)
	}
}

func readMsg(t *testing.T, r io.Reader, dst any) error {
	t.Helper()
	_ = setDeadlineRead(r, 2*time.Second)
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n == 0 || n > ipc.MaxMessageBytes {
		return fmt.Errorf("bad response length %d", n)
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return err
	}
	if dst == nil {
		return nil
	}
	return json.Unmarshal(buf, dst)
}

func setDeadlineRead(r io.Reader, d time.Duration) error {
	if c, ok := r.(interface{ SetReadDeadline(time.Time) error }); ok {
		return c.SetReadDeadline(time.Now().Add(d))
	}
	return nil
}

func setDeadlineWrite(w io.Writer, d time.Duration) error {
	if c, ok := w.(interface{ SetWriteDeadline(time.Time) error }); ok {
		return c.SetWriteDeadline(time.Now().Add(d))
	}
	return nil
}

type rawHello struct {
	Version int    `json:"version"`
	Type    string `json:"type"`
	Client  string `json:"client"`
	Nonce   string `json:"nonce"`
}

type rawHelloResp struct {
	Version     int    `json:"version"`
	Type        string `json:"type"`
	OK          bool   `json:"ok"`
	Session     string `json:"session"`
	ServerNonce string `json:"server_nonce"`
	ClientNonce string `json:"client_nonce"`
	MinVersion  int    `json:"min_version"`
	MaxVersion  int    `json:"max_version"`
	Error       *struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

type rawReq struct {
	Version   int             `json:"version"`
	Type      string          `json:"type"`
	ID        string          `json:"id"`
	Session   string          `json:"session"`
	Seq       uint64          `json:"seq"`
	Timestamp string          `json:"timestamp"`
	Action    string          `json:"action"`
	Params    json.RawMessage `json:"params,omitempty"`
}

type rawResp struct {
	Version int             `json:"version"`
	Type    string          `json:"type"`
	ID      string          `json:"id"`
	OK      bool            `json:"ok"`
	Result  json.RawMessage `json:"result"`
	Error   *struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

func helloRaw(t *testing.T, l *tcpPeerListener, peer ipc.PeerIdentity, version int) (io.ReadWriteCloser, rawHelloResp) {
	t.Helper()
	c := l.dialRaw(t, peer)
	nonce := "0123456789abcdef0123456789abcdef"
	writeMsg(t, c, rawHello{Version: version, Type: "hello", Client: "test-client", Nonce: nonce})
	var hr rawHelloResp
	if err := readMsg(t, c, &hr); err != nil {
		t.Fatalf("read hello response: %v", err)
	}
	return c, hr
}

func assertClosed(t *testing.T, c io.Reader) {
	t.Helper()
	// Drain any buffered error frame before EOF; fail only if stream stays open
	// until the read deadline (a timeout means the peer did NOT close).
	_ = setDeadlineRead(c, 2*time.Second)
	buf := make([]byte, 1024)
	for {
		_, err := c.Read(buf)
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				t.Fatal("expected connection to be closed, but read timed out (still open)")
			}
			return
		}
	}
}

func TestIPCHandshakeAuthzAndActions(t *testing.T) {
	l := newTCPPeerListener(t)
	s := startServer(t, ipc.ServerConfig{
		Version:     "v0.1.0-test",
		Authorizer:  ipc.LocalAdminPolicy(),
		ServiceMode: "console",
	}, l)

	if err := s.RegisterAction("echo", ipc.ActionSpec{
		Handler: func(ctx context.Context, peer ipc.PeerIdentity, params json.RawMessage) (any, error) {
			return map[string]any{"params": json.RawMessage(params), "peer_sid": peer.UserSID}, nil
		},
	}); err != nil {
		t.Fatalf("RegisterAction: %v", err)
	}

	t.Run("LocalSystem peer can handshake and call actions", func(t *testing.T) {
		peer := ipc.PeerIdentity{UserSID: "S-1-5-18", IsSystem: true, Elevated: true, AuthMethod: "test"}
		c, hr := helloRaw(t, l, peer, ipc.ProtocolVersion)
		defer c.Close()
		if !hr.OK {
			t.Fatalf("hello rejected: %+v", hr.Error)
		}
		if hr.Session == "" || hr.ServerNonce == "" || hr.MinVersion != 1 || hr.MaxVersion != 1 {
			t.Fatalf("unexpected hello fields: %+v", hr)
		}

		writeMsg(t, c, rawReq{Version: 1, Type: "request", ID: "req-1", Session: hr.Session, Seq: 1, Timestamp: time.Now().UTC().Format(time.RFC3339Nano), Action: "host.info"})
		var resp rawResp
		if err := readMsg(t, c, &resp); err != nil {
			t.Fatalf("read host.info: %v", err)
		}
		if !resp.OK || resp.ID != "req-1" {
			t.Fatalf("host.info failed: %+v", resp)
		}
		var info map[string]any
		if err := json.Unmarshal(resp.Result, &info); err != nil {
			t.Fatal(err)
		}
		if info["version"] != "v0.1.0-test" || info["service_mode"] != "console" {
			t.Fatalf("unexpected host.info: %v", info)
		}
	})

	t.Run("elevated administrator allowed", func(t *testing.T) {
		peer := ipc.PeerIdentity{UserSID: "S-1-5-21-1000", IsAdmin: true, Elevated: true, AuthMethod: "test"}
		c, hr := helloRaw(t, l, peer, ipc.ProtocolVersion)
		defer c.Close()
		if !hr.OK {
			t.Fatalf("elevated admin rejected: %+v", hr.Error)
		}
	})

	t.Run("non-admin peer rejected with forbidden", func(t *testing.T) {
		peer := ipc.PeerIdentity{UserSID: "S-1-5-21-1001", IsAdmin: false, Elevated: false, AuthMethod: "test"}
		c, hr := helloRaw(t, l, peer, ipc.ProtocolVersion)
		defer c.Close()
		if hr.OK || hr.Error == nil || hr.Error.Code != ipc.ErrForbidden {
			t.Fatalf("expected forbidden, got %+v", hr)
		}
		assertClosed(t, c)
	})

	t.Run("filtered non-elevated admin token rejected", func(t *testing.T) {
		peer := ipc.PeerIdentity{UserSID: "S-1-5-21-1000", IsAdmin: true, Elevated: false, AuthMethod: "test"}
		c, hr := helloRaw(t, l, peer, ipc.ProtocolVersion)
		defer c.Close()
		if hr.OK || hr.Error == nil || hr.Error.Code != ipc.ErrForbidden {
			t.Fatalf("expected forbidden for filtered admin, got %+v", hr)
		}
	})

	t.Run("zero-value peer fails closed", func(t *testing.T) {
		c, hr := helloRaw(t, l, ipc.PeerIdentity{}, ipc.ProtocolVersion)
		defer c.Close()
		if hr.OK || hr.Error == nil || hr.Error.Code != ipc.ErrForbidden {
			t.Fatalf("expected forbidden for zero peer, got %+v", hr)
		}
	})

	t.Run("unsupported version rejected and negotiated bounds returned", func(t *testing.T) {
		c, hr := helloRaw(t, l, ipc.PeerIdentity{IsSystem: true}, 999)
		defer c.Close()
		if hr.OK || hr.Error == nil || hr.Error.Code != ipc.ErrUnsupportedVersion {
			t.Fatalf("expected unsupported_version, got %+v", hr)
		}
		if hr.MinVersion != 1 || hr.MaxVersion != 1 {
			t.Fatalf("min/max version not advertised: %+v", hr)
		}
		assertClosed(t, c)
	})

	t.Run("typed client over stream completes handshake and calls", func(t *testing.T) {
		c := l.dialRaw(t, ipc.PeerIdentity{IsSystem: true})
		cli := ipc.NewClientOverStream(c, "typed-client")
		defer cli.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		if err := cli.Handshake(ctx); err != nil {
			t.Fatalf("typed Handshake: %v", err)
		}
		var pong map[string]any
		if err := cli.Call(ctx, "ping", map[string]any{}, &pong); err != nil {
			t.Fatalf("typed ping: %v", err)
		}
		if pong["pong"] != true {
			t.Fatalf("unexpected pong: %v", pong)
		}
	})
}
