package mgmtapi_test

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"github.com/zfsn114514/ZF-voice/server/internal/mgmtapi"
)

type testListener struct {
	ln    net.Listener
	peers chan ipc.PeerIdentity
}

func newTestListener(t *testing.T) *testListener {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	l := &testListener{ln: ln, peers: make(chan ipc.PeerIdentity, 16)}
	t.Cleanup(func() { _ = ln.Close() })
	return l
}

func (l *testListener) Endpoint() string { return l.ln.Addr().String() }
func (l *testListener) Close() error     { return l.ln.Close() }
func (l *testListener) Accept() (io.ReadWriteCloser, ipc.PeerIdentity, error) {
	c, err := l.ln.Accept()
	if err != nil {
		return nil, ipc.PeerIdentity{}, err
	}
	return c, <-l.peers, nil
}

func startTestServer(t *testing.T, cfg ipc.ServerConfig, l *testListener, provider hoststatus.SnapshotProvider) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	srv := ipc.NewServer(cfg)
	if err := mgmtapi.RegisterActions(srv, provider); err != nil {
		cancel()
		t.Fatalf("RegisterActions: %v", err)
	}
	done := make(chan error, 1)
	go func() { done <- srv.Serve(ctx, l) }()
	t.Cleanup(func() {
		cancel()
		_ = l.Close()
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			t.Error("Serve did not stop after cancellation")
		}
	})
}

func dialTestClient(t *testing.T, l *testListener, peer ipc.PeerIdentity) *ipc.Client {
	t.Helper()
	l.peers <- peer
	raw, err := net.DialTimeout("tcp", l.Endpoint(), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	cli := ipc.NewClientOverStream(raw, "mgmtapi-test")
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if err := cli.Handshake(ctx); err != nil {
		_ = cli.Close()
		t.Fatalf("Handshake: %v", err)
	}
	t.Cleanup(func() { _ = cli.Close() })
	return cli
}

func sampleProvider() hoststatus.SnapshotProvider {
	return hoststatus.SnapshotProviderFunc(func(context.Context) hoststatus.StatusSnapshot {
		return hoststatus.StatusSnapshot{
			SchemaVersion: hoststatus.SchemaVersion,
			Timestamp:     "2026-12-25T08:00:00Z",
			Management:    hoststatus.ManagementStatus{OK: true, State: hoststatus.ManagementStateRunning, Version: "mgmtapi-test"},
			LiveKit: hoststatus.LiveKitStatus{
				Managed: true,
				Process: hoststatus.LiveKitProcessStatus{State: hoststatus.ProcessStateRunning, Running: true, PID: 4242},
				Health:  hoststatus.LiveKitHealthStatus{State: hoststatus.HealthStateHealthy, Ready: true},
			},
			Registration:       hoststatus.UnconfiguredRegistrationStatus(),
			PublicReachability: hoststatus.UnverifiedPublicReachabilityStatus("unverified"),
		}
	})
}

func TestRegisterActionsRejectsNilAndDuplicate(t *testing.T) {
	srv := ipc.NewServer(ipc.ServerConfig{})
	if err := mgmtapi.RegisterActions(nil, sampleProvider()); err == nil {
		t.Fatal("nil server accepted")
	}
	if err := mgmtapi.RegisterActions(srv, nil); err == nil {
		t.Fatal("nil provider accepted")
	}
	if err := mgmtapi.RegisterActions(srv, sampleProvider()); err != nil {
		t.Fatalf("first registration failed: %v", err)
	}
	if err := mgmtapi.RegisterActions(srv, sampleProvider()); err == nil {
		t.Fatal("duplicate registration accepted")
	}
}

func TestStatusActionsRequireAdminEvenIfAuthorizerBypassed(t *testing.T) {
	l := newTestListener(t)
	cfg := ipc.ServerConfig{
		Authorizer:     func(ipc.PeerIdentity) error { return nil },
		RequestTimeout: 2 * time.Second,
	}
	startTestServer(t, cfg, l, sampleProvider())

	nonAdmin := ipc.PeerIdentity{UserSID: "S-1-5-21-1", IsAdmin: false, Elevated: false}
	cli := dialTestClient(t, l, nonAdmin)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	if _, err := mgmtapi.GetHostStatus(ctx, cli); err == nil || !strings.Contains(err.Error(), ipc.ErrForbidden) {
		t.Fatalf("host.status as non-admin: err = %v, want forbidden", err)
	}
	if _, err := mgmtapi.GetLiveKitStatus(ctx, cli); err == nil || !strings.Contains(err.Error(), ipc.ErrForbidden) {
		t.Fatalf("livekit.status as non-admin: err = %v, want forbidden", err)
	}
	// Rejection must not close the authenticated session.
	var pong map[string]any
	if err := cli.Call(ctx, "ping", map[string]any{}, &pong); err != nil || pong["pong"] != true {
		t.Fatalf("ping after forbidden status calls: pong=%v err=%v", pong, err)
	}

	admin := ipc.PeerIdentity{UserSID: ipc.LocalSystemSID, IsSystem: true, IsAdmin: true, Elevated: true}
	adminCli := dialTestClient(t, l, admin)
	snap, err := mgmtapi.GetHostStatus(ctx, adminCli)
	if err != nil || !snap.Management.OK || snap.LiveKit.Process.PID != 4242 {
		t.Fatalf("host.status as admin: snap=%+v err=%v", snap, err)
	}
	lk, err := mgmtapi.GetLiveKitStatus(ctx, adminCli)
	if err != nil || !lk.Health.Ready || lk.Process.PID != 4242 {
		t.Fatalf("livekit.status as admin: lk=%+v err=%v", lk, err)
	}
}

func TestStatusActionsRejectExtraParamsWithoutClosingSession(t *testing.T) {
	l := newTestListener(t)
	startTestServer(t, ipc.ServerConfig{RequestTimeout: 2 * time.Second}, l, sampleProvider())
	cli := dialTestClient(t, l, ipc.PeerIdentity{UserSID: ipc.LocalSystemSID, IsSystem: true})
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	for _, params := range []any{map[string]any{"verbose": true}, []string{"unexpected"}} {
		var out json.RawMessage
		err := cli.Call(ctx, hoststatus.ActionHostStatus, params, &out)
		if err == nil || !strings.Contains(err.Error(), ipc.ErrBadRequest) {
			t.Fatalf("params %v: err = %v, want bad_request", params, err)
		}
	}
	// Empty object, null, and omitted params are all accepted.
	var snap hoststatus.StatusSnapshot
	if err := cli.Call(ctx, hoststatus.ActionHostStatus, map[string]any{}, &snap); err != nil {
		t.Fatalf("empty object params rejected: %v", err)
	}
	if err := cli.Call(ctx, hoststatus.ActionLiveKitStatus, nil, &snap.LiveKit); err != nil {
		t.Fatalf("nil params rejected: %v", err)
	}
}

func TestStatusActionsHonorRequestTimeout(t *testing.T) {
	l := newTestListener(t)
	slow := hoststatus.SnapshotProviderFunc(func(ctx context.Context) hoststatus.StatusSnapshot {
		select {
		case <-time.After(500 * time.Millisecond):
		case <-ctx.Done():
		}
		return sampleProvider().Snapshot(ctx)
	})
	startTestServer(t, ipc.ServerConfig{RequestTimeout: 60 * time.Millisecond}, l, slow)
	cli := dialTestClient(t, l, ipc.PeerIdentity{UserSID: ipc.LocalSystemSID, IsSystem: true})
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	start := time.Now()
	_, err := mgmtapi.GetHostStatus(ctx, cli)
	var ipcErr *ipc.Error
	if !errors.As(err, &ipcErr) || ipcErr.Code != ipc.ErrTimeout {
		t.Fatalf("slow provider err = %v, want request_timeout", err)
	}
	if time.Since(start) > time.Second {
		t.Fatalf("timeout took too long: %v", time.Since(start))
	}
}

func TestStatusSnapshotContainsNoSecretFieldNames(t *testing.T) {
	snap := sampleProvider().Snapshot(context.Background())
	b, err := json.Marshal(snap)
	if err != nil {
		t.Fatal(err)
	}
	for _, forbidden := range []string{"api_secret", "api_key", "dpapi", "session", "password", "token"} {
		if strings.Contains(strings.ToLower(string(b)), forbidden) {
			t.Fatalf("snapshot leaked forbidden field name %q: %s", forbidden, string(b))
		}
	}
}
