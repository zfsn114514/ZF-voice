//go:build linux

package ipc_test

import (
	"context"
	"path/filepath"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

func TestLinuxDevUnixSocketFallback(t *testing.T) {
	sockPath := filepath.Join(t.TempDir(), "dev.sock")
	l, err := ipc.Listen(sockPath)
	if err != nil {
		t.Fatalf("Listen: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	s := ipc.NewServer(ipc.ServerConfig{Version: "linux-dev"})
	done := make(chan error, 1)
	go func() { done <- s.Serve(ctx, l) }()
	defer func() {
		cancel()
		<-done
	}()

	c, err := ipc.DialClient(ctx, sockPath, "linux-test")
	if err != nil {
		t.Fatalf("DialClient: %v", err)
	}
	defer c.Close()

	cctx, ccancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer ccancel()
	var info map[string]any
	if err := c.Call(cctx, "host.info", nil, &info); err != nil {
		t.Fatalf("host.info: %v", err)
	}
	if info["version"] != "linux-dev" {
		t.Fatalf("unexpected host.info: %+v", info)
	}

	// A second listener must NOT hijack an active Unix socket path by unlinking it.
	dup, dupErr := ipc.Listen(sockPath)
	if dupErr == nil {
		_ = dup.Close()
		t.Fatal("second Listen succeeded on an already-served Unix socket path")
	}
	// Original server must still be reachable on its socket path.
	c2, err := ipc.DialClient(ctx, sockPath, "linux-test-2")
	if err != nil {
		t.Fatalf("original listener broken after rejected duplicate Listen: %v", err)
	}
	_ = c2.Close()
}
