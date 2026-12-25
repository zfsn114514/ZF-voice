package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/host"
)

func testMgmtPipe(t *testing.T) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		return fmt.Sprintf(`\\.\pipe\ZFVoiceCLITest-%d-%d`, os.Getpid(), time.Now().UnixNano())
	}
	return filepath.Join(t.TempDir(), "cli.sock")
}

func TestRunStatusOverProtectedIPC(t *testing.T) {
	pipeName := testMgmtPipe(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- host.Run(ctx, config.Config{ListenAddr: addr, PipeName: pipeName}, "cli-test-build")
	}()
	defer func() {
		cancel()
		<-done
	}()

	deadline := time.Now().Add(3 * time.Second)
	for {
		c, derr := net.DialTimeout("tcp", addr, 100*time.Millisecond)
		if derr == nil {
			_ = c.Close()
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("host.Run health endpoint not ready: %v", derr)
		}
		time.Sleep(20 * time.Millisecond)
	}

	// Capture stdout from runStatus.
	oldStdout := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stdout = w
	code := runStatus([]string{"-pipe", pipeName})
	_ = w.Close()
	os.Stdout = oldStdout
	outBytes, readErr := io.ReadAll(r)
	_ = r.Close()
	if readErr != nil {
		t.Fatal(readErr)
	}
	if code != 0 {
		t.Fatalf("runStatus exit code = %d, output = %s", code, string(outBytes))
	}
	var got map[string]any
	if err := json.Unmarshal(outBytes, &got); err != nil {
		t.Fatalf("runStatus output is not JSON: %v\n%s", err, string(outBytes))
	}
	if got["version"] != "cli-test-build" || got["service_mode"] != "console" {
		t.Fatalf("unexpected status output: %v", got)
	}
	if strings.Contains(string(outBytes), "api_secret") {
		t.Fatalf("status output leaked secret field names: %s", string(outBytes))
	}

	if badCode := runStatus([]string{"-pipe", "invalid endpoint with spaces!"}); badCode != 2 {
		t.Fatalf("invalid pipe name exit code = %d, want 2", badCode)
	}
}
