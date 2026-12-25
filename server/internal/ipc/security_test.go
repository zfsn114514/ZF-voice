package ipc_test

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

func newRequest(id string, seq uint64, session string) rawReq {
	return rawReq{
		Version:   1,
		Type:      "request",
		ID:        id,
		Session:   session,
		Seq:       seq,
		Timestamp: time.Now().UTC().Format(time.RFC3339Nano),
		Action:    "ping",
	}
}

func expectErrCode(t *testing.T, c io.Reader, wantCode string, closeExpected bool) rawResp {
	t.Helper()
	var resp rawResp
	if err := readMsg(t, c, &resp); err != nil {
		t.Fatalf("expected structured error %q, got read error: %v", wantCode, err)
	}
	if resp.OK || resp.Error == nil || resp.Error.Code != wantCode {
		b, _ := json.Marshal(resp)
		t.Fatalf("expected error code %q, got %s", wantCode, string(b))
	}
	if closeExpected {
		assertClosed(t, c)
	}
	return resp
}

func TestIPCRejectsReplayExpiryAndSessionTheft(t *testing.T) {
	l := newTCPPeerListener(t)
	startServer(t, ipc.ServerConfig{
		Version:    "sec-test",
		Authorizer: ipc.LocalAdminPolicy(),
	}, l)
	sysPeer := ipc.PeerIdentity{UserSID: "S-1-5-18", IsSystem: true, Elevated: true}

	t.Run("replayed sequence number rejected and closed", func(t *testing.T) {
		c, hr := helloRaw(t, l, sysPeer, 1)
		defer c.Close()
		writeMsg(t, c, newRequest("r1", 1, hr.Session))
		var ok rawResp
		if err := readMsg(t, c, &ok); err != nil || !ok.OK {
			t.Fatalf("first request failed: %+v err=%v", ok, err)
		}
		writeMsg(t, c, newRequest("r2", 1, hr.Session))
		expectErrCode(t, c, ipc.ErrReplay, true)
	})

	t.Run("sequence gap rejected", func(t *testing.T) {
		c, hr := helloRaw(t, l, sysPeer, 1)
		defer c.Close()
		writeMsg(t, c, newRequest("r1", 1, hr.Session))
		var ok rawResp
		_ = readMsg(t, c, &ok)
		writeMsg(t, c, newRequest("r3", 3, hr.Session))
		expectErrCode(t, c, ipc.ErrBadRequest, true)
	})

	t.Run("duplicate request id with fresh sequence rejected", func(t *testing.T) {
		c, hr := helloRaw(t, l, sysPeer, 1)
		defer c.Close()
		writeMsg(t, c, newRequest("same-id", 1, hr.Session))
		var ok rawResp
		_ = readMsg(t, c, &ok)
		writeMsg(t, c, newRequest("same-id", 2, hr.Session))
		expectErrCode(t, c, ipc.ErrReplay, true)
	})

	t.Run("old timestamp rejected as expired", func(t *testing.T) {
		c, hr := helloRaw(t, l, sysPeer, 1)
		defer c.Close()
		req := newRequest("old1", 1, hr.Session)
		req.Timestamp = time.Now().Add(-5 * time.Minute).UTC().Format(time.RFC3339Nano)
		writeMsg(t, c, req)
		expectErrCode(t, c, ipc.ErrExpired, true)
	})

	t.Run("far future timestamp rejected as expired", func(t *testing.T) {
		c, hr := helloRaw(t, l, sysPeer, 1)
		defer c.Close()
		req := newRequest("fut1", 1, hr.Session)
		req.Timestamp = time.Now().Add(5 * time.Minute).UTC().Format(time.RFC3339Nano)
		writeMsg(t, c, req)
		expectErrCode(t, c, ipc.ErrExpired, true)
	})

	t.Run("malformed timestamp rejected", func(t *testing.T) {
		c, hr := helloRaw(t, l, sysPeer, 1)
		defer c.Close()
		req := newRequest("badts", 1, hr.Session)
		req.Timestamp = "not-a-time"
		writeMsg(t, c, req)
		expectErrCode(t, c, ipc.ErrBadRequest, true)
	})

	t.Run("forged session credential rejected", func(t *testing.T) {
		c, _ := helloRaw(t, l, sysPeer, 1)
		defer c.Close()
		writeMsg(t, c, newRequest("forge1", 1, "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef"))
		expectErrCode(t, c, ipc.ErrUnauthorized, true)
	})

	t.Run("session from connection A cannot be used on connection B", func(t *testing.T) {
		cA, hrA := helloRaw(t, l, sysPeer, 1)
		defer cA.Close()
		cB, hrB := helloRaw(t, l, sysPeer, 1)
		defer cB.Close()
		if hrA.Session == hrB.Session {
			t.Fatal("two connections received the same session token")
		}
		writeMsg(t, cB, newRequest("theft1", 1, hrA.Session))
		expectErrCode(t, cB, ipc.ErrUnauthorized, true)
		// Connection A must still work normally after theft attempt on B.
		writeMsg(t, cA, newRequest("okA", 1, hrA.Session))
		var okA rawResp
		if err := readMsg(t, cA, &okA); err != nil || !okA.OK {
			t.Fatalf("legitimate session A was broken: %+v err=%v", okA, err)
		}
	})

	t.Run("request sent without hello is rejected", func(t *testing.T) {
		c := l.dialRaw(t, sysPeer)
		defer c.Close()
		writeMsg(t, c, newRequest("nohello", 1, "abc"))
		assertClosed(t, c)
	})

	t.Run("unknown action returns error without dropping session", func(t *testing.T) {
		c, hr := helloRaw(t, l, sysPeer, 1)
		defer c.Close()
		bad := newRequest("u1", 1, hr.Session)
		bad.Action = "nonexistent.action"
		writeMsg(t, c, bad)
		expectErrCode(t, c, ipc.ErrUnknownAction, false)
		writeMsg(t, c, newRequest("u2", 2, hr.Session))
		var ok rawResp
		if err := readMsg(t, c, &ok); err != nil || !ok.OK {
			t.Fatalf("valid request after unknown_action failed: %+v err=%v", ok, err)
		}
	})

	t.Run("internal handler errors are not leaked to clients", func(t *testing.T) {
		l2 := newTCPPeerListener(t)
		s2 := startServer(t, ipc.ServerConfig{}, l2)
		if err := s2.RegisterAction("fail", ipc.ActionSpec{
			Handler: func(ctx context.Context, peer ipc.PeerIdentity, params json.RawMessage) (any, error) {
				return nil, errors.New(`secret-path C:\ProgramData\ZFVoice\Secrets password=hunter2`)
			},
		}); err != nil {
			t.Fatal(err)
		}
		c, hr := helloRaw(t, l2, ipc.PeerIdentity{IsSystem: true}, 1)
		defer c.Close()
		req := newRequest("f1", 1, hr.Session)
		req.Action = "fail"
		writeMsg(t, c, req)
		resp := expectErrCode(t, c, ipc.ErrHandler, false)
		if strings.Contains(resp.Error.Message, "hunter2") || strings.Contains(resp.Error.Message, "Secrets") {
			t.Fatalf("internal secret leaked in error message: %s", resp.Error.Message)
		}
	})
}

func TestIPCRejectsMalformedAndOversizedFrames(t *testing.T) {
	l := newTCPPeerListener(t)
	startServer(t, ipc.ServerConfig{}, l)
	peer := ipc.PeerIdentity{IsSystem: true}

	sendRaw := func(payload []byte, declaredLen uint32) io.ReadWriteCloser {
		c := l.dialRaw(t, peer)
		hdr := make([]byte, 4)
		binary.BigEndian.PutUint32(hdr, declaredLen)
		_ = setDeadlineWrite(c, time.Second)
		if _, err := c.Write(hdr); err != nil {
			t.Fatal(err)
		}
		if len(payload) > 0 {
			if _, err := c.Write(payload); err != nil {
				t.Fatal(err)
			}
		}
		return c
	}

	t.Run("non-JSON hello closes connection", func(t *testing.T) {
		c := sendRaw([]byte("this is not json"), uint32(len("this is not json")))
		defer c.Close()
		assertClosed(t, c)
	})

	t.Run("unknown fields rejected", func(t *testing.T) {
		c, hr := helloRaw(t, l, peer, 1)
		defer c.Close()
		req := newRequest("uf1", 1, hr.Session)
		raw, _ := json.Marshal(req)
		// Inject unknown privilege-escalation-looking field.
		injected := append(raw[:len(raw)-1], []byte(`,"is_admin":true`)...)
		hdr := make([]byte, 4)
		binary.BigEndian.PutUint32(hdr, uint32(len(injected)))
		_, _ = c.Write(hdr)
		_, _ = c.Write(injected)
		assertClosed(t, c)
	})

	t.Run("trailing JSON in one frame rejected", func(t *testing.T) {
		payload := []byte(`{"version":1,"type":"hello","client":"a","nonce":"0123456789abcdef"}{"x":1}`)
		c := sendRaw(payload, uint32(len(payload)))
		defer c.Close()
		// Server either replies bad_request hello error or closes; must close connection.
		_ = setDeadlineRead(c, 2*time.Second)
		buf := make([]byte, 4096)
		n, err := c.Read(buf)
		if err == nil {
			// If bytes were returned (error response), next read must observe close.
			assertClosed(t, c)
		}
		_ = n
	})

	t.Run("zero-length frame rejected", func(t *testing.T) {
		c := sendRaw(nil, 0)
		defer c.Close()
		assertClosed(t, c)
	})

	t.Run("oversized declared length rejected before reading body", func(t *testing.T) {
		// Send ONLY the 4-byte length header declaring >64 MiB; server must close
		// immediately without waiting for body or allocating huge buffers.
		c := sendRaw(nil, 64*1024*1024)
		defer c.Close()
		start := time.Now()
		assertClosed(t, c)
		if time.Since(start) > 1*time.Second {
			t.Fatal("oversized frame rejection took too long")
		}
	})

	t.Run("oversized request id rejected", func(t *testing.T) {
		c, hr := helloRaw(t, l, peer, 1)
		defer c.Close()
		longID := make([]byte, 300)
		for i := range longID {
			longID[i] = 'a'
		}
		writeMsg(t, c, newRequest(string(longID), 1, hr.Session))
		expectErrCode(t, c, ipc.ErrBadRequest, true)
	})
}

func TestIPCResourceLimitsAndShutdown(t *testing.T) {
	t.Run("slowloris client that never sends hello is disconnected", func(t *testing.T) {
		l := newTCPPeerListener(t)
		startServer(t, ipc.ServerConfig{HandshakeTimeout: 120 * time.Millisecond}, l)
		c := l.dialRaw(t, ipc.PeerIdentity{IsSystem: true})
		defer c.Close()
		start := time.Now()
		assertClosed(t, c)
		if time.Since(start) > 1*time.Second {
			t.Fatalf("handshake timeout took too long: %v", time.Since(start))
		}
	})

	t.Run("idle connection is closed after IdleTimeout", func(t *testing.T) {
		l := newTCPPeerListener(t)
		startServer(t, ipc.ServerConfig{IdleTimeout: 120 * time.Millisecond}, l)
		c, hr := helloRaw(t, l, ipc.PeerIdentity{IsSystem: true}, 1)
		if !hr.OK {
			t.Fatal("hello failed")
		}
		defer c.Close()
		start := time.Now()
		assertClosed(t, c)
		if time.Since(start) > 1*time.Second {
			t.Fatalf("idle timeout took too long: %v", time.Since(start))
		}
	})

	t.Run("hung action times out and returns structured error", func(t *testing.T) {
		l := newTCPPeerListener(t)
		s := startServer(t, ipc.ServerConfig{RequestTimeout: 80 * time.Millisecond}, l)
		if err := s.RegisterAction("hang", ipc.ActionSpec{
			Handler: func(ctx context.Context, peer ipc.PeerIdentity, params json.RawMessage) (any, error) {
				time.Sleep(500 * time.Millisecond)
				return "done", nil
			},
		}); err != nil {
			t.Fatal(err)
		}
		c, hr := helloRaw(t, l, ipc.PeerIdentity{IsSystem: true}, 1)
		defer c.Close()
		req := newRequest("h1", 1, hr.Session)
		req.Action = "hang"
		writeMsg(t, c, req)
		start := time.Now()
		expectErrCode(t, c, ipc.ErrTimeout, false)
		if time.Since(start) > time.Second {
			t.Fatal("timeout response too slow")
		}
	})

	t.Run("connection cap protects server without killing healthy sessions", func(t *testing.T) {
		l := newTCPPeerListener(t)
		startServer(t, ipc.ServerConfig{MaxConnections: 2}, l)
		peer := ipc.PeerIdentity{IsSystem: true}
		c1, hr1 := helloRaw(t, l, peer, 1)
		defer c1.Close()
		c2, hr2 := helloRaw(t, l, peer, 1)
		defer c2.Close()

		// Open several extra connections beyond the cap.
		var extra []io.ReadWriteCloser
		for i := 0; i < 4; i++ {
			c := l.dialRaw(t, peer)
			defer c.Close()
			writeMsg(t, c, rawHello{Version: 1, Type: "hello", Client: "extra", Nonce: "0123456789abcdef0123456789abcdef"})
			extra = append(extra, c)
		}
		time.Sleep(50 * time.Millisecond)

		// Existing sessions still function.
		writeMsg(t, c1, newRequest("c1", 1, hr1.Session))
		writeMsg(t, c2, newRequest("c2", 1, hr2.Session))
		var r1, r2 rawResp
		if err := readMsg(t, c1, &r1); err != nil || !r1.OK {
			t.Fatalf("session 1 degraded: %+v %v", r1, err)
		}
		if err := readMsg(t, c2, &r2); err != nil || !r2.OK {
			t.Fatalf("session 2 degraded: %+v %v", r2, err)
		}
	})

	t.Run("Serve shutdown closes active streams and returns promptly", func(t *testing.T) {
		l := newTCPPeerListener(t)
		ctx, cancel := context.WithCancel(context.Background())
		s := ipc.NewServer(ipc.ServerConfig{})
		done := make(chan error, 1)
		go func() { done <- s.Serve(ctx, l) }()

		c1, hr1 := helloRaw(t, l, ipc.PeerIdentity{IsSystem: true}, 1)
		c2, _ := helloRaw(t, l, ipc.PeerIdentity{IsSystem: true}, 1)
		if !hr1.OK {
			t.Fatal("hello failed")
		}

		start := time.Now()
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("Serve returned error on clean shutdown: %v", err)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("Serve did not stop within 2s of context cancellation")
		}
		if time.Since(start) > time.Second {
			t.Fatal("shutdown slower than expected")
		}
		assertClosed(t, c1)
		assertClosed(t, c2)
		_ = c1.Close()
		_ = c2.Close()

		// Verify listener itself is closed.
		_, err := net.DialTimeout("tcp", l.Endpoint(), 200*time.Millisecond)
		if err == nil {
			t.Fatal("listener still accepting connections after Serve shutdown")
		}
		var ne *net.OpError
		if err != nil && !errors.As(err, &ne) {
			t.Logf("dial after close error: %v", err)
		}
	})
}
