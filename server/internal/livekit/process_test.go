package livekit

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestNewProcessManagerRequiresAbsolutePaths(t *testing.T) {
	_, err := NewProcessManager(ProcessConfig{
		Executable: "livekit-server",
		LogPath:    filepath.Join(t.TempDir(), "livekit.log"),
	})
	if err == nil {
		t.Fatal("expected relative executable path to be rejected")
	}
}

func TestProcessManagerStartStopAndLog(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("test helper uses the Unix sleep executable")
	}
	dir := t.TempDir()
	logPath := filepath.Join(dir, "logs", "livekit.log")
	manager, err := NewProcessManager(ProcessConfig{
		Executable: "/bin/sh",
		Args:       []string{"-c", "echo livekit-started; exec sleep 30"},
		LogPath:    logPath,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := manager.Start(); err != nil {
		t.Fatal(err)
	}
	state := manager.State()
	if !state.Running || state.PID == 0 {
		t.Fatalf("unexpected running state: %+v", state)
	}
	if err := manager.Start(); err == nil {
		t.Fatal("second Start() should fail while process is running")
	}
	logDeadline := time.Now().Add(time.Second)
	for {
		if data, readErr := os.ReadFile(logPath); readErr == nil && len(data) > 0 {
			break
		}
		if time.Now().After(logDeadline) {
			t.Fatal("process did not write its startup log")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := manager.Stop(3 * time.Second); err != nil {
		t.Fatal(err)
	}
	if manager.State().Running {
		t.Fatal("process still reports running after Stop()")
	}
	data, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) == "" {
		t.Fatal("expected process output in log")
	}
}

func TestRotatingLogKeepsOneBackup(t *testing.T) {
	path := filepath.Join(t.TempDir(), "livekit.log")
	writer, err := newRotatingLog(path, 8)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := writer.Write([]byte("12345678")); err != nil {
		t.Fatal(err)
	}
	if _, err := writer.Write([]byte("next")); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path + ".1"); err != nil {
		t.Fatalf("expected rotated backup: %v", err)
	}
	current, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(current) != "next" {
		t.Fatalf("current log = %q, want next", current)
	}
}
