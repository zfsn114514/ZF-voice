package livekit

import (
	"context"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
	"strings"
)

func TestSupervisorStopsOnContextCancellation(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("test helper uses the Unix sleep executable")
	}
	manager, err := NewProcessManager(ProcessConfig{
		Executable: "/bin/sh",
		Args:       []string{"-c", "sleep 30"},
		LogPath:    filepath.Join(t.TempDir(), "livekit.log"),
	})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- Supervise(ctx, manager, RestartPolicy{
			MaxRestarts: 1,
			BaseDelay:   time.Millisecond,
			MaxDelay:    time.Millisecond,
			StableAfter: time.Hour,
		})
	}()
	deadline := time.Now().Add(3 * time.Second)
	for !manager.State().Running && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if !manager.State().Running {
		cancel()
		t.Fatal("supervisor did not start child process")
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Supervise() returned error after cancellation: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("supervisor did not stop after context cancellation")
	}
	if manager.State().Running {
		t.Fatal("child process is still running after cancellation")
	}
}

func TestSupervisorEnforcesRestartLimit(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("test helper uses the Unix shell")
	}
	manager, err := NewProcessManager(ProcessConfig{
		Executable: "/bin/sh",
		Args:       []string{"-c", "exit 1"},
		LogPath:    filepath.Join(t.TempDir(), "livekit.log"),
	})
	if err != nil {
		t.Fatal(err)
	}
	err = Supervise(context.Background(), manager, RestartPolicy{
		MaxRestarts: 1,
		BaseDelay:   time.Millisecond,
		MaxDelay:    time.Millisecond,
		StableAfter: time.Hour,
	})
	if err == nil || !strings.Contains(err.Error(), "restart limit") {
		t.Fatalf("Supervise() error = %v, want restart-limit error", err)
	}
}


func TestSupervisorRequiresReadinessBeforeRunning(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("test helper uses the Unix sleep executable")
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNotAcceptable)
	}))
	defer server.Close()

	manager, err := NewProcessManager(ProcessConfig{
		Executable: "/bin/sh",
		Args:       []string{"-c", "sleep 30"},
		LogPath:    filepath.Join(t.TempDir(), "livekit.log"),
	})
	if err != nil {
		t.Fatal(err)
	}
	err = Supervise(context.Background(), manager, RestartPolicy{
		MaxRestarts:    0,
		BaseDelay:      time.Millisecond,
		MaxDelay:       time.Millisecond,
		StableAfter:    time.Hour,
		StartupTimeout: 40 * time.Millisecond,
		Probe:          &HealthProbe{URL: server.URL, Client: server.Client()},
	})
	if err == nil || !strings.Contains(err.Error(), "restart limit") {
		t.Fatalf("Supervise() error = %v, want readiness failure", err)
	}
	if manager.State().Running {
		t.Fatal("LiveKit process was not stopped after readiness timeout")
	}
}
