package host

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

func testPipeEndpoint(t *testing.T) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		return fmt.Sprintf(`\\.\pipe\ZFVoiceHostTest-%d-%d`, os.Getpid(), time.Now().UnixNano())
	}
	return filepath.Join(t.TempDir(), "mgmt.sock")
}

func freeLoopbackAddr(t *testing.T) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	_ = ln.Close()
	return addr
}

func TestRunStartsAndStops(t *testing.T) {
	address := freeLoopbackAddr(t)
	pipeName := testPipeEndpoint(t)
	cfg := config.Config{ListenAddr: address, PipeName: pipeName}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- Run(ctx, cfg, "test")
	}()

	client := &http.Client{Timeout: time.Second}
	deadline := time.Now().Add(3 * time.Second)
	for {
		resp, reqErr := client.Get("http://" + address + "/healthz")
		if reqErr == nil {
			_ = resp.Body.Close()
			if resp.StatusCode != http.StatusOK {
				t.Fatalf("health status = %d", resp.StatusCode)
			}
			break
		}
		if time.Now().After(deadline) {
			cancel()
			t.Fatalf("server did not start: %v", reqErr)
		}
		time.Sleep(20 * time.Millisecond)
	}

	// HTTP surface is strictly health-only.
	if resp, err := client.Get("http://" + address + "/admin"); err == nil {
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound {
			t.Fatalf("GET /admin over HTTP returned %d, want 404", resp.StatusCode)
		}
	} else {
		t.Fatalf("GET /admin request failed unexpectedly: %v", err)
	}

	// Management calls succeed over authenticated IPC.
	ictx, icancel := context.WithTimeout(context.Background(), 3*time.Second)
	cli, err := ipc.DialClient(ictx, pipeName, "host-test")
	icancel()
	if err != nil {
		cancel()
		t.Fatalf("DialClient over protected IPC: %v", err)
	}
	callCtx, callCancel := context.WithTimeout(context.Background(), 2*time.Second)
	var info map[string]any
	err = cli.Call(callCtx, "host.info", map[string]any{}, &info)
	callCancel()
	_ = cli.Close()
	if err != nil {
		cancel()
		t.Fatalf("host.info over IPC: %v", err)
	}
	if info["version"] != "test" || info["service_mode"] != "console" {
		t.Fatalf("unexpected host.info over IPC: %+v", info)
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("server did not stop after context cancellation")
	}

	// After Run returns, HTTP is closed and IPC endpoint can be re-bound immediately.
	if resp, err := client.Get("http://" + address + "/healthz"); err == nil {
		_ = resp.Body.Close()
		t.Fatal("HTTP health listener still serving after Run returned")
	}
	rebound, err := ipc.Listen(pipeName)
	if err != nil {
		t.Fatalf("IPC endpoint was not cleaned up for restart: %v", err)
	}
	_ = rebound.Close()
}

func TestRunRefusesToServeHTTPWithoutProtectedIPC(t *testing.T) {
	pipeName := testPipeEndpoint(t)
	occupied, err := ipc.Listen(pipeName)
	if err != nil {
		t.Fatal(err)
	}
	defer occupied.Close()

	address := freeLoopbackAddr(t)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	err = Run(ctx, config.Config{ListenAddr: address, PipeName: pipeName}, "test")
	if err == nil {
		t.Fatal("Run succeeded even though protected IPC endpoint was already occupied")
	}

	// Loopback HTTP must NOT be listening in a half-started state.
	c, dialErr := net.DialTimeout("tcp", address, 300*time.Millisecond)
	if dialErr == nil {
		_ = c.Close()
		t.Fatal("loopback HTTP listener started even though IPC failed to bind")
	}
}
