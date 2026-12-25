package main

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"os"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/host"
)

func captureRunStatus(t *testing.T, args []string) (int, string) {
	t.Helper()
	oldStdout := os.Stdout
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stdout = w
	code := runStatus(args)
	_ = w.Close()
	os.Stdout = oldStdout
	out, err := io.ReadAll(r)
	_ = r.Close()
	if err != nil {
		t.Fatal(err)
	}
	return code, string(out)
}

func TestRunStatusIncludesFiveDimensionStatus(t *testing.T) {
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
		done <- host.Run(ctx, config.Config{ListenAddr: addr, PipeName: pipeName}, "status-cli-test")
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

	code, out := captureRunStatus(t, []string{"-pipe", pipeName})
	if code != 0 {
		t.Fatalf("status exit code = %d, output = %s", code, out)
	}
	var full map[string]any
	if err := json.Unmarshal([]byte(out), &full); err != nil {
		t.Fatalf("invalid JSON output: %v\n%s", err, out)
	}
	if full["version"] != "status-cli-test" {
		t.Fatalf("missing host.info fields: %v", full)
	}
	statusMap, ok := full["status"].(map[string]any)
	if !ok {
		t.Fatalf("missing status object in CLI output: %v", full)
	}
	lk := statusMap["livekit"].(map[string]any)
	if lk["managed"] != false {
		t.Fatalf("console mode without supervisor must report managed=false: %v", lk)
	}
	reg := statusMap["registration"].(map[string]any)
	if reg["state"] != "unconfigured" || reg["registered"] != false {
		t.Fatalf("unexpected default registration in CLI status: %v", reg)
	}
	pr := statusMap["public_reachability"].(map[string]any)
	if pr["state"] != "unverified" || pr["reachable"] != false {
		t.Fatalf("unexpected default public reachability in CLI status: %v", pr)
	}

	code, out = captureRunStatus(t, []string{"-pipe", pipeName, "-livekit"})
	if code != 0 {
		t.Fatalf("status -livekit exit code = %d, output = %s", code, out)
	}
	var lkOnly map[string]any
	if err := json.Unmarshal([]byte(out), &lkOnly); err != nil {
		t.Fatalf("invalid livekit JSON: %v", err)
	}
	if _, ok := lkOnly["process"]; !ok {
		t.Fatalf("livekit-only output missing process: %s", out)
	}
	if _, ok := lkOnly["health"]; !ok {
		t.Fatalf("livekit-only output missing health: %s", out)
	}
}
