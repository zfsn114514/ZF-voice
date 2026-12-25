package host

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"github.com/zfsn114514/ZF-voice/server/internal/mgmtapi"
)

func TestHostStatusOverIPCAndNotHTTP(t *testing.T) {
	address := freeLoopbackAddr(t)
	pipeName := testPipeEndpoint(t)
	cfg := config.Config{ListenAddr: address, PipeName: pipeName}

	custom := hoststatus.StatusSnapshot{
		SchemaVersion: hoststatus.SchemaVersion,
		Timestamp:     time.Now().UTC().Format(time.RFC3339Nano),
		LiveKit: hoststatus.LiveKitStatus{
			Managed: true,
			Process: hoststatus.LiveKitProcessStatus{
				State: hoststatus.ProcessStateRunning, Running: true, PID: 4242,
			},
			Health: hoststatus.LiveKitHealthStatus{State: hoststatus.HealthStateHealthy, Ready: true},
		},
		Registration:       hoststatus.UnconfiguredRegistrationStatus(),
		PublicReachability: hoststatus.UnverifiedPublicReachabilityStatus("not checked yet"),
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- Run(ctx, cfg, "a02-test", WithStatusProvider(hoststatus.SnapshotProviderFunc(func(context.Context) hoststatus.StatusSnapshot {
			return custom
		})))
	}()
	defer func() {
		cancel()
		<-done
	}()

	hc := &http.Client{Timeout: time.Second}
	deadline := time.Now().Add(3 * time.Second)
	for {
		resp, err := hc.Get("http://" + address + "/readyz")
		if err == nil {
			_ = resp.Body.Close()
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("health endpoint not ready: %v", err)
		}
		time.Sleep(20 * time.Millisecond)
	}
	// Status is never exposed over loopback HTTP.
	for _, path := range []string{"/status", "/host.status", "/livekit", "/api/status"} {
		resp, err := hc.Get("http://" + address + path)
		if err != nil {
			t.Fatal(err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound {
			t.Fatalf("GET %s over HTTP returned %d, want 404", path, resp.StatusCode)
		}
	}

	ictx, icancel := context.WithTimeout(context.Background(), 3*time.Second)
	cli, err := ipc.DialClient(ictx, pipeName, "host-status-test")
	icancel()
	if err != nil {
		t.Fatalf("DialClient: %v", err)
	}
	defer cli.Close()

	cctx, ccancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer ccancel()
	snap, err := mgmtapi.GetHostStatus(cctx, cli)
	if err != nil {
		t.Fatalf("GetHostStatus: %v", err)
	}
	if !snap.Management.OK || snap.LiveKit.Process.PID != 4242 || !snap.LiveKit.Health.Ready {
		t.Fatalf("unexpected host.status over IPC: %+v", snap)
	}
	lk, err := mgmtapi.GetLiveKitStatus(cctx, cli)
	if err != nil || lk.Process.PID != 4242 {
		t.Fatalf("GetLiveKitStatus: lk=%+v err=%v", lk, err)
	}

	// Builtin host.info remains intact for backwards compatibility.
	var info map[string]any
	if err := cli.Call(cctx, "host.info", map[string]any{}, &info); err != nil || info["version"] != "a02-test" {
		t.Fatalf("host.info: info=%v err=%v", info, err)
	}
	b, err := json.Marshal(snap)
	if err != nil {
		t.Fatalf("marshal snapshot: %v", err)
	}
	for _, forbidden := range []string{"api_secret", "api_key"} {
		if strings.Contains(string(b), forbidden) {
			t.Fatalf("snapshot JSON leaked forbidden field %s", forbidden)
		}
	}
}
