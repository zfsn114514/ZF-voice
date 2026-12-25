package livekit

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
)

// TestLiveKitStatusHelperProcess is launched as a child process by the tests
// below. Using os.Args[0] keeps the supervisor tests portable across Windows
// and Linux CI without relying on /bin/sh or sleep.
func TestLiveKitStatusHelperProcess(t *testing.T) {
	if os.Getenv("ZFVOICE_STATUS_HELPER") != "1" {
		return
	}
	switch os.Getenv("ZFVOICE_STATUS_HELPER_MODE") {
	case "sleep":
		// Sleep in a loop so Go's deadlock detector does not abort the helper.
		for {
			time.Sleep(time.Hour)
		}
	case "exit":
		os.Exit(1)
	default:
		os.Exit(2)
	}
}

func newHelperProcessManager(t *testing.T, mode string) *ProcessManager {
	t.Helper()
	mgr, err := NewProcessManager(ProcessConfig{
		Executable: os.Args[0],
		Args:       []string{"-test.run=^TestLiveKitStatusHelperProcess$"},
		Env: []string{
			"ZFVOICE_STATUS_HELPER=1",
			"ZFVOICE_STATUS_HELPER_MODE=" + mode,
		},
		LogPath: filepath.Join(t.TempDir(), "livekit.log"),
	})
	if err != nil {
		t.Fatal(err)
	}
	return mgr
}

func newProbeFixture() (*httptest.Server, *HealthProbe, *atomic.Int32, *atomic.Bool) {
	var status atomic.Int32
	var slow atomic.Bool
	status.Store(http.StatusOK)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if slow.Load() {
			time.Sleep(150 * time.Millisecond)
		}
		w.WriteHeader(int(status.Load()))
	}))
	return server, &HealthProbe{URL: server.URL, Client: server.Client()}, &status, &slow
}

func waitStatus(t *testing.T, tracker *StatusTracker, timeout time.Duration, match func(hoststatus.LiveKitStatus) bool) hoststatus.LiveKitStatus {
	t.Helper()
	deadline := time.Now().Add(timeout)
	var last hoststatus.LiveKitStatus
	for time.Now().Before(deadline) {
		last = tracker.LiveKitStatus()
		if match(last) {
			return last
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("status did not reach expected state within %v; last = %+v", timeout, last)
	return last
}

func TestStatusTrackerInvariantsAndSecretScrubbing(t *testing.T) {
	tracker := NewStatusTracker()
	initial := tracker.LiveKitStatus()
	if !initial.Managed || initial.Process.State != hoststatus.ProcessStateStopped ||
		initial.Process.Running || initial.Health.State != hoststatus.HealthStateUnknown || initial.Health.Ready {
		t.Fatalf("unexpected initial tracker state: %+v", initial)
	}
	tracker.MarkProcessStarted(1234, time.Now())
	tracker.SetHealth(hoststatus.HealthStateHealthy, true, 3*time.Millisecond, nil)
	tracker.MarkFailed(os.ErrNotExist)
	got := tracker.LiveKitStatus()
	if got.Process.Running || got.Process.PID != 0 || got.Process.State != hoststatus.ProcessStateFailed ||
		got.Health.Ready || got.Health.State != hoststatus.HealthStateUnhealthy {
		t.Fatalf("failed tracker must not report running or healthy: %+v", got)
	}
	tracker.MarkFailed(errors.New("api_secret=supersecret\npassword: hunter2\n" + strings.Repeat("x", 600)))
	got = tracker.LiveKitStatus()
	if strings.Contains(got.Process.LastError, "supersecret") || strings.Contains(got.Process.LastError, "hunter2") ||
		strings.ContainsAny(got.Process.LastError, "\r\n") || len(got.Process.LastError) > 600 {
		t.Fatalf("last_error was not sanitized: %q", got.Process.LastError)
	}
	if !strings.Contains(got.Process.LastError, "[redacted]") {
		t.Fatalf("expected secret redaction in last_error: %q", got.Process.LastError)
	}
	tracker.MarkStopped()
	got = tracker.LiveKitStatus()
	if got.Process.State != hoststatus.ProcessStateStopped || got.Process.LastError != "" ||
		got.Health.State != hoststatus.HealthStateUnknown || got.Health.Ready {
		t.Fatalf("unexpected stopped state: %+v", got)
	}
}

func TestSuperviseWithStatusStartupAndPeriodicHealth(t *testing.T) {
	server, probe, status, slow := newProbeFixture()
	defer server.Close()
	mgr := newHelperProcessManager(t, "sleep")
	tracker := NewStatusTracker()
	policy := RestartPolicy{
		MaxRestarts:         0,
		BaseDelay:           time.Millisecond,
		MaxDelay:            time.Millisecond,
		StableAfter:         time.Hour,
		StartupTimeout:      2 * time.Second,
		StartupPollInterval: 10 * time.Millisecond,
		HealthInterval:      30 * time.Millisecond,
		ProbeTimeout:        40 * time.Millisecond,
		Probe:               probe,
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- SuperviseWithStatus(ctx, mgr, policy, tracker) }()

	healthy := waitStatus(t, tracker, 3*time.Second, func(s hoststatus.LiveKitStatus) bool {
		return s.Process.Running && s.Process.PID > 0 && s.Health.State == hoststatus.HealthStateHealthy && s.Health.Ready
	})
	if healthy.Process.StartedAt == "" || healthy.Process.State != hoststatus.ProcessStateRunning {
		t.Fatalf("unexpected running status: %+v", healthy)
	}

	status.Store(http.StatusServiceUnavailable)
	unhealthy := waitStatus(t, tracker, 2*time.Second, func(s hoststatus.LiveKitStatus) bool {
		return s.Health.State == hoststatus.HealthStateUnhealthy && !s.Health.Ready && s.Health.ConsecutiveFailures > 0
	})
	if !unhealthy.Process.Running || unhealthy.Process.PID != healthy.Process.PID {
		t.Fatalf("periodic health failure must not kill or restart the process: %+v", unhealthy)
	}

	status.Store(http.StatusOK)
	recovered := waitStatus(t, tracker, 2*time.Second, func(s hoststatus.LiveKitStatus) bool {
		return s.Health.State == hoststatus.HealthStateHealthy && s.Health.Ready && s.Health.ConsecutiveFailures == 0
	})
	if !recovered.Process.Running {
		t.Fatalf("process should stay running after health recovery: %+v", recovered)
	}

	slow.Store(true)
	timedOut := waitStatus(t, tracker, 2*time.Second, func(s hoststatus.LiveKitStatus) bool {
		return s.Health.State == hoststatus.HealthStateTimeout && !s.Health.Ready
	})
	if !timedOut.Process.Running {
		t.Fatalf("periodic probe timeout must not kill the process: %+v", timedOut)
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("SuperviseWithStatus after cancel: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("SuperviseWithStatus did not stop after cancel")
	}
	final := tracker.LiveKitStatus()
	if final.Process.State != hoststatus.ProcessStateStopped || final.Process.Running ||
		final.Health.Ready || mgr.State().Running {
		t.Fatalf("cancelled supervisor must stop child and report stopped: %+v", final)
	}
}

func TestSuperviseWithStatusMissingExecutableFails(t *testing.T) {
	mgr, err := NewProcessManager(ProcessConfig{
		Executable: filepath.Join(t.TempDir(), "missing-livekit-server.exe"),
		LogPath:    filepath.Join(t.TempDir(), "livekit.log"),
	})
	if err != nil {
		t.Fatal(err)
	}
	tracker := NewStatusTracker()
	if err := SuperviseWithStatus(context.Background(), mgr, DefaultRestartPolicy(), tracker); err == nil {
		t.Fatal("SuperviseWithStatus succeeded with missing executable")
	}
	got := tracker.LiveKitStatus()
	if got.Process.State != hoststatus.ProcessStateFailed || got.Process.Running || got.Process.LastError == "" || got.Health.Ready {
		t.Fatalf("missing executable must be reported as failed: %+v", got)
	}
}

func TestSuperviseWithStatusCrashRestartAndBudget(t *testing.T) {
	t.Run("restart-after-crash", func(t *testing.T) {
		mgr := newHelperProcessManager(t, "sleep")
		tracker := NewStatusTracker()
		policy := RestartPolicy{MaxRestarts: 1, BaseDelay: 10 * time.Millisecond, MaxDelay: 10 * time.Millisecond, StableAfter: time.Hour}
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan error, 1)
		go func() { done <- SuperviseWithStatus(ctx, mgr, policy, tracker) }()
		waitStatus(t, tracker, 3*time.Second, func(s hoststatus.LiveKitStatus) bool {
			return s.Process.Running && s.Process.PID > 0
		})
		if err := mgr.Stop(2 * time.Second); err != nil {
			t.Fatalf("Stop initial child: %v", err)
		}
		restarted := waitStatus(t, tracker, 3*time.Second, func(s hoststatus.LiveKitStatus) bool {
			return s.Process.Running && s.Process.RestartCount == 1
		})
		if restarted.Process.State != hoststatus.ProcessStateRunning {
			t.Fatalf("expected running after restart: %+v", restarted)
		}
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("SuperviseWithStatus after cancel: %v", err)
			}
		case <-time.After(5 * time.Second):
			t.Fatal("supervisor did not stop after cancel")
		}
	})

	t.Run("restart-budget-exhausted", func(t *testing.T) {
		mgr := newHelperProcessManager(t, "exit")
		tracker := NewStatusTracker()
		policy := RestartPolicy{MaxRestarts: 1, BaseDelay: 5 * time.Millisecond, MaxDelay: 5 * time.Millisecond, StableAfter: time.Hour}
		err := SuperviseWithStatus(context.Background(), mgr, policy, tracker)
		if err == nil || !strings.Contains(err.Error(), "restart limit") {
			t.Fatalf("expected restart limit error, got %v", err)
		}
		got := tracker.LiveKitStatus()
		if got.Process.State != hoststatus.ProcessStateFailed || got.Process.Running ||
			got.Process.RestartCount != 1 || got.Process.LastError == "" || got.Health.Ready {
			t.Fatalf("budget exhaustion must report failed: %+v", got)
		}
	})
}

func TestSuperviseWithStatusStartupProbeTimeoutAndUnhealthy(t *testing.T) {
	t.Run("timeout", func(t *testing.T) {
		server, probe, _, slow := newProbeFixture()
		defer server.Close()
		slow.Store(true)
		mgr := newHelperProcessManager(t, "sleep")
		tracker := NewStatusTracker()
		policy := RestartPolicy{
			MaxRestarts:         0,
			StartupTimeout:      150 * time.Millisecond,
			StartupPollInterval: 10 * time.Millisecond,
			ProbeTimeout:        40 * time.Millisecond,
			Probe:               probe,
		}
		err := SuperviseWithStatus(context.Background(), mgr, policy, tracker)
		if err == nil || !strings.Contains(err.Error(), "startup readiness probe failed") {
			t.Fatalf("expected startup probe failure, got %v", err)
		}
		got := tracker.LiveKitStatus()
		if got.Process.State != hoststatus.ProcessStateFailed || got.Process.Running ||
			got.Health.State != hoststatus.HealthStateTimeout || got.Health.Ready ||
			mgr.State().Running {
			t.Fatalf("startup timeout must report failed/timeout and stop child: %+v", got)
		}
	})

	t.Run("non-200", func(t *testing.T) {
		server, probe, status, _ := newProbeFixture()
		defer server.Close()
		status.Store(http.StatusServiceUnavailable)
		mgr := newHelperProcessManager(t, "sleep")
		tracker := NewStatusTracker()
		policy := RestartPolicy{
			MaxRestarts:         0,
			StartupTimeout:      120 * time.Millisecond,
			StartupPollInterval: 10 * time.Millisecond,
			ProbeTimeout:        40 * time.Millisecond,
			Probe:               probe,
		}
		err := SuperviseWithStatus(context.Background(), mgr, policy, tracker)
		if err == nil || !strings.Contains(err.Error(), "startup readiness probe failed") {
			t.Fatalf("expected startup probe failure, got %v", err)
		}
		got := tracker.LiveKitStatus()
		if got.Process.State != hoststatus.ProcessStateFailed || got.Health.State != hoststatus.HealthStateUnhealthy || got.Health.Ready {
			t.Fatalf("non-200 startup must report unhealthy: %+v", got)
		}
	})
}
