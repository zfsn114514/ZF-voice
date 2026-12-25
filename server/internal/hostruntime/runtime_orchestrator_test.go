package hostruntime

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"github.com/zfsn114514/ZF-voice/server/internal/livekit"
	"github.com/zfsn114514/ZF-voice/server/internal/mgmtapi"
)

func testOrchPipe(t *testing.T) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		return fmt.Sprintf(`\\.\pipe\ZFVoiceOrchTest-%d-%d`, os.Getpid(), time.Now().UnixNano())
	}
	return filepath.Join(t.TempDir(), "orch.sock")
}

func freeOrchAddr(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()
	return addr
}

func TestRunWithSupervisorSurvivesLiveKitFailure(t *testing.T) {
	pipeName := testOrchPipe(t)
	addr := freeOrchAddr(t)
	cfg := config.Config{ListenAddr: addr, PipeName: pipeName}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	done := make(chan error, 1)
	go func() {
		done <- runWithSupervisor(ctx, cfg, "orch-test", "windows-service", func(context.Context, *livekit.StatusTracker) error {
			return errors.New("pinned LiveKit release install failed: download timeout")
		})
	}()

	deadline := time.Now().Add(5 * time.Second)
	for {
		ictx, icancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
		cli, err := ipc.DialClient(ictx, pipeName, "orch-test")
		icancel()
		if err == nil {
			var status struct {
				Management struct {
					OK          bool   `json:"ok"`
					ServiceMode string `json:"service_mode"`
				} `json:"management"`
				LiveKit struct {
					Managed bool `json:"managed"`
					Process struct {
						State     string `json:"state"`
						Running   bool   `json:"running"`
						LastError string `json:"last_error"`
					} `json:"process"`
					Health struct {
						Ready bool `json:"ready"`
					} `json:"health"`
				} `json:"livekit"`
				Registration struct {
					State      string `json:"state"`
					Registered bool   `json:"registered"`
					Reason     string `json:"reason"`
				} `json:"registration"`
				PublicReachability struct {
					State     string `json:"state"`
					Reachable bool   `json:"reachable"`
				} `json:"public_reachability"`
			}
			cctx, ccancel := context.WithTimeout(context.Background(), 2*time.Second)
			err = cli.Call(cctx, "host.status", map[string]any{}, &status)
			ccancel()
			_ = cli.Close()
			if err == nil {
				if !status.Management.OK || status.Management.ServiceMode != "windows-service" {
					cancel()
					t.Fatalf("management status not alive: %+v", status.Management)
				}
				if !status.LiveKit.Managed || status.LiveKit.Process.State != "failed" || status.LiveKit.Process.Running {
					cancel()
					t.Fatalf("expected failed managed LiveKit state, got: %+v", status.LiveKit)
				}
				if !strings.Contains(status.LiveKit.Process.LastError, "download timeout") || status.LiveKit.Health.Ready {
					cancel()
					t.Fatalf("expected readable LiveKit error and not-ready health: %+v", status.LiveKit)
				}
				if status.Registration.State != "unconfigured" || status.Registration.Registered || status.Registration.Reason == "" {
					cancel()
					t.Fatalf("expected honest unconfigured registration: %+v", status.Registration)
				}
				if status.PublicReachability.State != "unverified" || status.PublicReachability.Reachable {
					cancel()
					t.Fatalf("expected unverified public reachability by default: %+v", status.PublicReachability)
				}
				break
			}
		}
		if time.Now().After(deadline) {
			cancel()
			t.Fatal("management API did not serve host.status after LiveKit startup failure")
		}
		time.Sleep(30 * time.Millisecond)
	}

	// Management API is still responsive via typed helper and HTTP stays health-only.
	ictx, icancel := context.WithTimeout(context.Background(), 2*time.Second)
	cli, err := ipc.DialClient(ictx, pipeName, "orch-test-typed")
	icancel()
	if err != nil {
		cancel()
		t.Fatalf("dial management IPC: %v", err)
	}
	s, err := mgmtapi.GetHostStatus(ctx, cli)
	_ = cli.Close()
	if err != nil || s.LiveKit.Process.State != "failed" {
		cancel()
		t.Fatalf("typed host.status failed: snap=%+v err=%v", s, err)
	}

	hc := &http.Client{Timeout: time.Second}
	resp, err := hc.Get("http://" + addr + "/readyz")
	if err != nil {
		cancel()
		t.Fatalf("GET /readyz: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	var ready map[string]any
	_ = json.Unmarshal(body, &ready)
	if resp.StatusCode != http.StatusOK || ready["ready"] != true {
		cancel()
		t.Fatalf("unexpected /readyz response: %d %s", resp.StatusCode, string(body))
	}
	r404, err := hc.Get("http://" + addr + "/livekit")
	if err == nil {
		_ = r404.Body.Close()
		if r404.StatusCode != http.StatusNotFound {
			cancel()
			t.Fatalf("HTTP /livekit returned %d, want 404", r404.StatusCode)
		}
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("runWithSupervisor returned %v after ctx cancellation", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("runWithSupervisor did not stop after cancellation")
	}
}

func TestRunWithSupervisorCancelsLiveKitWhenManagementFails(t *testing.T) {
	pipeName := testOrchPipe(t)
	occupied, err := ipc.Listen(pipeName)
	if err != nil {
		t.Fatal(err)
	}
	defer occupied.Close()

	lkStopped := make(chan struct{})
	err = runWithSupervisor(context.Background(), config.Config{
		ListenAddr: freeOrchAddr(t),
		PipeName:   pipeName,
	}, "orch-test", "console", func(ctx context.Context, _ *livekit.StatusTracker) error {
		<-ctx.Done()
		close(lkStopped)
		return ctx.Err()
	})
	if err == nil {
		t.Fatal("runWithSupervisor succeeded despite occupied management IPC")
	}
	select {
	case <-lkStopped:
	case <-time.After(3 * time.Second):
		t.Fatal("LiveKit runner was not cancelled after management API bind failure")
	}
}

func TestPublicReachabilitySourceConfig(t *testing.T) {
	if publicReachabilitySource("") != nil {
		t.Fatal("empty public URL must yield nil source (aggregator default)")
	}
	bad := publicReachabilitySource("http://127.0.0.1:7880/")
	if bad == nil {
		t.Fatal("non-HTTPS public URL should yield explicit unverified source")
	}
	st := bad.PublicReachabilityStatus(context.Background())
	if st.State != "unverified" || st.Reachable || st.Reason == "" {
		t.Fatalf("unexpected invalid public URL status: %+v", st)
	}
	good := publicReachabilitySource("https://voice.example.com:8443/path?x=1")
	if good == nil {
		t.Fatal("valid https public URL should yield cached checker")
	}
}
