package config

import (
	"os"
	"testing"
)

func TestLoadDefaultsToLoopback(t *testing.T) {
	t.Setenv("ZFVOICE_LISTEN_ADDR", "")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.ListenAddr != defaultListenAddr {
		t.Fatalf("ListenAddr = %q, want %q", cfg.ListenAddr, defaultListenAddr)
	}
}

func TestLoadAcceptsCustomLoopbackPort(t *testing.T) {
	t.Setenv("ZFVOICE_LISTEN_ADDR", "127.0.0.1:17891")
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
		{"localhost:17890", false},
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
	if err := os.Setenv("ZFVOICE_LISTEN_ADDR", address); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Unsetenv("ZFVOICE_LISTEN_ADDR") })

	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.ListenAddr != address {
		t.Fatalf("ListenAddr = %q, want %q", cfg.ListenAddr, address)
	}
}
