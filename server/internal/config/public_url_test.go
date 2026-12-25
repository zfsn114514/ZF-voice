package config

import "testing"

func TestLoadPublicURLOptional(t *testing.T) {
	t.Setenv("ZFVOICE_PUBLIC_URL", "  https://voice.example.com:8443/  ")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.PublicURL != "https://voice.example.com:8443/" {
		t.Fatalf("PublicURL = %q, want trimmed URL", cfg.PublicURL)
	}

	t.Setenv("ZFVOICE_PUBLIC_URL", "")
	cfg, err = Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if cfg.PublicURL != "" {
		t.Fatalf("PublicURL = %q, want empty default", cfg.PublicURL)
	}
}
