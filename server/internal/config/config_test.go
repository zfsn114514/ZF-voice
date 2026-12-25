package config

import (
	"os"
	"strings"
	"testing"

	"github.com/zfsn114514/ZF-voice/server/internal/ipc"
)

func TestLoadDefaultsToLoopback(t *testing.T) {
	t.Setenv("ZFVOICE_LISTEN_ADDR", "")
	t.Setenv("ZFVOICE_PIPE_NAME", "")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.ListenAddr != defaultListenAddr {
		t.Fatalf("ListenAddr = %q, want %q", cfg.ListenAddr, defaultListenAddr)
	}
	if cfg.PipeName != ipc.DefaultEndpoint() {
		t.Fatalf("PipeName = %q, want %q", cfg.PipeName, ipc.DefaultEndpoint())
	}
}

func TestLoadAcceptsCustomLoopbackPort(t *testing.T) {
	t.Setenv("ZFVOICE_LISTEN_ADDR", "127.0.0.1:17891")
	t.Setenv("ZFVOICE_PIPE_NAME", "")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.ListenAddr != "127.0.0.1:17891" {
		t.Fatalf("ListenAddr = %q", cfg.ListenAddr)
	}
}

func TestLoadRejectsNonLoopbackAddress(t *testing.T) {
	t.Setenv("ZFVOICE_LISTEN_ADDR", "0.0.0.0:17890")
	t.Setenv("ZFVOICE_PIPE_NAME", "")
	if _, err := Load(); err == nil {
		t.Fatal("Load() accepted a non-loopback address")
	}
}

func TestValidateListenAddr(t *testing.T) {
	tests := []struct {
		address string
		wantErr bool
	}{
		{"127.0.0.1:17890", false},
		{"[::1]:17890", false},
		{"localhost:17890", true},
		{"0.0.0.0:17890", true},
		{"192.168.1.10:17890", true},
		{"127.0.0.1:0", true},
		{"127.0.0.1:70000", true},
		{"not-an-address", true},
	}
	for _, tt := range tests {
		t.Run(tt.address, func(t *testing.T) {
			err := ValidateListenAddr(tt.address)
			if (err != nil) != tt.wantErr {
				t.Fatalf("ValidateListenAddr(%q) error = %v, wantErr %v", tt.address, err, tt.wantErr)
			}
		})
	}
}

func TestEnvironmentOverrideIsRead(t *testing.T) {
	const address = "127.0.0.1:17892"
	t.Setenv("ZFVOICE_LISTEN_ADDR", address)
	t.Setenv("ZFVOICE_PIPE_NAME", "")

	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.ListenAddr != address {
		t.Fatalf("ListenAddr = %q, want %q", cfg.ListenAddr, address)
	}
}

func TestPipeNameEnvironmentAndValidation(t *testing.T) {
	custom := `\\.\pipe\ZFVoiceHost.Custom.Dev_1`
	if os.PathSeparator != '\\' {
		custom = "/tmp/zfvoice-custom-dev.sock"
	}
	t.Setenv("ZFVOICE_LISTEN_ADDR", "")
	t.Setenv("ZFVOICE_PIPE_NAME", custom)
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() rejected custom IPC endpoint: %v", err)
	}
	if cfg.PipeName != custom {
		t.Fatalf("PipeName = %q, want %q", cfg.PipeName, custom)
	}

	// Excessively long endpoint strings must be rejected on both platforms.
	t.Setenv("ZFVOICE_PIPE_NAME", strings.Repeat("a", 300))
	if _, err := Load(); err == nil {
		t.Fatal("Load() accepted an excessively long IPC endpoint")
	}
}
