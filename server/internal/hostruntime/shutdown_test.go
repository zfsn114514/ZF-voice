package hostruntime

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
	"github.com/zfsn114514/ZF-voice/server/internal/livekit"
)

func fastShutdownPolicy() ShutdownPolicy {
	return ShutdownPolicy{
		APITimeout:       60 * time.Millisecond,
		LiveKitTimeout:   60 * time.Millisecond,
		ForceKillTimeout: 20 * time.Millisecond,
		ForceKillGrace:   40 * time.Millisecond,
	}
}

func TestRunShutdownSuccessOrder(t *testing.T) {
	apiFinished := make(chan struct{})
	lkDone := make(chan struct{})
	var phases []ShutdownPhase
	var calls []string
	report := RunShutdown(context.Background(), ShutdownDeps{
		CancelAPI:     func() { calls = append(calls, "api-cancel"); close(apiFinished) },
		APIFinished:   apiFinished,
		CancelLiveKit: func() { calls = append(calls, "lk-cancel"); close(lkDone) },
		LiveKitDone:   lkDone,
	}, fastShutdownPolicy(), func(p ShutdownPhase) { phases = append(phases, p) })

	if err := report.Err(); err != nil {
		t.Fatalf("shutdown returned error: %v", err)
	}
	if !report.APIStopped || !report.LiveKitStopped || report.Forced {
		t.Fatalf("unexpected report: %+v", report)
	}
	wantPhases := []ShutdownPhase{PhaseStoppingAPI, PhaseStoppingLiveKit, PhaseCompleted}
	if len(phases) != len(wantPhases) {
		t.Fatalf("phases = %v, want %v", phases, wantPhases)
	}
	for i := range wantPhases {
		if phases[i] != wantPhases[i] {
			t.Fatalf("phases = %v, want %v", phases, wantPhases)
		}
	}
	if len(calls) != 2 || calls[0] != "api-cancel" || calls[1] != "lk-cancel" {
		t.Fatalf("cancel order = %v, want api-cancel then lk-cancel", calls)
	}
}

func TestRunShutdownAPITimeoutStillStopsLiveKit(t *testing.T) {
	apiFinished := make(chan struct{}) // never closes
	lkDone := make(chan struct{})
	report := RunShutdown(context.Background(), ShutdownDeps{
		CancelAPI:     func() {},
		APIFinished:   apiFinished,
		CancelLiveKit: func() { close(lkDone) },
		LiveKitDone:   lkDone,
	}, fastShutdownPolicy(), nil)

	if report.APIStopped || !report.LiveKitStopped || report.Forced {
		t.Fatalf("unexpected report: %+v", report)
	}
	if err := report.Err(); err == nil || !strings.Contains(err.Error(), "management API shutdown timed out") {
		t.Fatalf("expected API timeout error, got %v", err)
	}
	if len(report.Order) != 3 || report.Order[0] != PhaseStoppingAPI || report.Order[1] != PhaseStoppingLiveKit {
		t.Fatalf("shutdown continued after API timeout? phases = %v", report.Order)
	}
}

func TestRunShutdownForceTerminatesLiveKitOnTimeout(t *testing.T) {
	apiFinished := make(chan struct{})
	lkDone := make(chan struct{})
	close(apiFinished)
	var forceTimeout time.Duration
	report := RunShutdown(context.Background(), ShutdownDeps{
		APIFinished:      apiFinished,
		LiveKitDone:      lkDone,
		ForceStopLiveKit: func(timeout time.Duration) error { forceTimeout = timeout; close(lkDone); return nil },
	}, fastShutdownPolicy(), nil)

	if err := report.Err(); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !report.Forced || !report.LiveKitStopped {
		t.Fatalf("expected force termination confirmed: %+v", report)
	}
	if forceTimeout != fastShutdownPolicy().ForceKillTimeout {
		t.Fatalf("force timeout = %v, want %v", forceTimeout, fastShutdownPolicy().ForceKillTimeout)
	}
	wantPhases := []ShutdownPhase{PhaseStoppingAPI, PhaseStoppingLiveKit, PhaseForceTerminating, PhaseCompleted}
	if len(report.Order) != len(wantPhases) {
		t.Fatalf("phases = %v, want %v", report.Order, wantPhases)
	}
	for i := range wantPhases {
		if report.Order[i] != wantPhases[i] {
			t.Fatalf("phases = %v, want %v", report.Order, wantPhases)
		}
	}
}

func TestRunShutdownDoesNotMaskForceKillFailure(t *testing.T) {
	apiFinished := make(chan struct{})
	lkDone := make(chan struct{}) // never closes
	close(apiFinished)
	report := RunShutdown(context.Background(), ShutdownDeps{
		APIFinished:      apiFinished,
		LiveKitDone:      lkDone,
		ForceStopLiveKit: func(time.Duration) error { return errors.New("job terminate failed") },
	}, fastShutdownPolicy(), nil)

	if report.LiveKitStopped || !report.Forced {
		t.Fatalf("must not claim LiveKit stopped: %+v", report)
	}
	err := report.Err()
	if err == nil || !strings.Contains(err.Error(), "force termination failed") || !strings.Contains(err.Error(), "timed out") {
		t.Fatalf("expected combined force-kill and exit-timeout errors, got %v", err)
	}
}

func TestRunShutdownReportsMissingForceHook(t *testing.T) {
	apiFinished := make(chan struct{})
	lkDone := make(chan struct{})
	close(apiFinished)
	report := RunShutdown(context.Background(), ShutdownDeps{
		APIFinished: apiFinished,
		LiveKitDone: lkDone,
	}, fastShutdownPolicy(), nil)
	if err := report.Err(); err == nil || !strings.Contains(err.Error(), "no force-stop hook") {
		t.Fatalf("expected missing force-stop hook error, got %v", err)
	}
}

func TestRunShutdownPolicyBounds(t *testing.T) {
	if DefaultShutdownPolicy().TotalBudget() > 45*time.Second {
		t.Fatal("default shutdown budget must fit SCM StopPending WaitHint (45s)")
	}
	if _, err := (ShutdownPolicy{APITimeout: -time.Second}).Normalize(); err == nil {
		t.Fatal("negative timeout accepted")
	}
	clamped, err := (ShutdownPolicy{
		APITimeout:       time.Hour,
		LiveKitTimeout:   time.Hour,
		ForceKillTimeout: time.Hour,
		ForceKillGrace:   time.Hour,
	}).Normalize()
	if err != nil {
		t.Fatal(err)
	}
	if clamped.APITimeout != MaxShutdownStepTimeout || clamped.ForceKillGrace != MaxForceKillGrace {
		t.Fatalf("policy not clamped: %+v", clamped)
	}
}

func TestStoppingStatusProviderReflectsPhasesWithoutChangingSchema(t *testing.T) {
	phases := &phaseTracker{}
	base := hoststatus.NewAggregator(hoststatus.AggregatorConfig{
		Version: "shutdown-test", ServiceMode: "windows-service", ProtocolVersion: ipc.ProtocolVersion,
		LiveKit: hoststatus.LiveKitStatusSourceFunc(func() hoststatus.LiveKitStatus {
			return hoststatus.LiveKitStatus{
				Managed: true,
				Process: hoststatus.LiveKitProcessStatus{State: hoststatus.ProcessStateRunning, Running: true, PID: 42},
				Health:  hoststatus.LiveKitHealthStatus{State: hoststatus.HealthStateHealthy, Ready: true},
			}
		}),
	})
	provider := stoppingStatusProvider{base: base, phase: phases.get}

	snap := provider.Snapshot(context.Background())
	if snap.LiveKit.Detail != "" || snap.Management.State != hoststatus.ManagementStateRunning || !snap.Management.OK {
		t.Fatalf("running snapshot unexpected: %+v", snap)
	}
	for _, p := range []ShutdownPhase{PhaseStoppingAPI, PhaseStoppingLiveKit, PhaseForceTerminating} {
		phases.set(p)
		snap = provider.Snapshot(context.Background())
		if snap.LiveKit.Detail != StatusDetailForPhase(p) {
			t.Fatalf("phase %v detail = %q", p, snap.LiveKit.Detail)
		}
		// Frozen invariants remain intact while stopping.
		if snap.SchemaVersion != hoststatus.SchemaVersion || !snap.Management.OK ||
			snap.Management.State != hoststatus.ManagementStateRunning {
			t.Fatalf("stopping status violated management contract: %+v", snap)
		}
		if !snap.LiveKit.Process.Running && snap.LiveKit.Health.Ready {
			t.Fatal("health ready while process stopped")
		}
		if snap.Registration.Registered || snap.PublicReachability.Reachable {
			t.Fatal("stopping status forged registration or reachability")
		}
		data, err := json.Marshal(snap)
		if err != nil {
			t.Fatal(err)
		}
		var fields map[string]any
		if err := json.Unmarshal(data, &fields); err != nil {
			t.Fatal(err)
		}
		if len(fields) != 6 {
			t.Fatalf("five-dimension snapshot changed field count: %v", fields)
		}
		for _, forbidden := range []string{"api_secret", "token", "https://", "ZFVOICE"} {
			if strings.Contains(string(data), forbidden) {
				t.Fatalf("snapshot leaked %q: %s", forbidden, data)
			}
		}
	}
}

func testShutdownPipe(t *testing.T) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		return fmt.Sprintf(`\\.\pipe\ZFVoiceShutdownTest-%d-%d`, os.Getpid(), time.Now().UnixNano())
	}
	return filepath.Join(t.TempDir(), "shutdown.sock")
}

func freeShutdownAddr(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()
	return addr
}

func TestRunWithShutdownDoesNotMaskLiveKitExitFailure(t *testing.T) {
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	policy := ShutdownPolicy{
		APITimeout:       2 * time.Second,
		LiveKitTimeout:   40 * time.Millisecond,
		ForceKillTimeout: 20 * time.Millisecond,
		ForceKillGrace:   20 * time.Millisecond,
	}
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(150 * time.Millisecond)
		cancel()
	}()
	err := runWithShutdown(ctx, config.Config{
		ListenAddr: freeShutdownAddr(t),
		PipeName:   testShutdownPipe(t),
	}, "shutdown-test", "windows-service", func(ctx context.Context, _ *livekit.StatusTracker) error {
		<-ctx.Done()
		<-release // deliberately stubborn supervisor
		return ctx.Err()
	}, policy)
	if err == nil || !strings.Contains(err.Error(), "no force-stop hook") {
		t.Fatalf("expected shutdown error when LiveKit never exits, got %v", err)
	}
}

func TestRegisterLiveKitForceStopClearsOnExit(t *testing.T) {
	unregister := registerLiveKitForceStop(nil)
	unregister() // nil process must be a safe no-op
	if activeLiveKitForceStop() != nil {
		t.Fatal("nil registration installed a hook")
	}
}
