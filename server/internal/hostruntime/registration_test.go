package hostruntime

import (
	"testing"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
)

func TestNewRegistrationManagerDisabledWhenNotConfigured(t *testing.T) {
	store := hoststatus.NewMemoryRegistrationStore()
	mgr, err := newRegistrationManager(config.Config{}, store, nil, "console")
	if err != nil {
		t.Fatalf("newRegistrationManager() error = %v", err)
	}
	if mgr != nil {
		t.Fatal("newRegistrationManager() returned a manager without a control-plane URL")
	}
	if got := store.RegistrationStatus().State; got != hoststatus.RegistrationStateUnconfigured {
		t.Fatalf("registration state = %q, want unconfigured", got)
	}
}

func TestNewRegistrationManagerRejectsInvalidControlPlaneConfig(t *testing.T) {
	store := hoststatus.NewMemoryRegistrationStore()
	for name, cfg := range map[string]config.Config{
		"plain http": {ControlPlaneURL: "http://control.example.com"},
		"bad url":    {ControlPlaneURL: "not a url"},
	} {
		t.Run(name, func(t *testing.T) {
			mgr, err := newRegistrationManager(cfg, store, nil, "windows-service")
			if err == nil && mgr != nil {
				t.Fatal("invalid registration config was accepted")
			}
		})
	}
}

func TestNewRegistrationManagerBuildsForHTTPS(t *testing.T) {
	store := hoststatus.NewMemoryRegistrationStore()
	mgr, err := newRegistrationManager(config.Config{
		ControlPlaneURL:  "https://control.example.com",
		EnrollmentToken:  "enrollment-token-value",
		LiveKitPublicURL: "wss://voice.example.com",
	}, store, nil, "console")
	if err != nil {
		t.Fatalf("newRegistrationManager() error = %v", err)
	}
	if mgr == nil {
		t.Fatal("newRegistrationManager() returned nil for a valid HTTPS config")
	}
	if got := mgr.Status().State; got != hoststatus.RegistrationStateUnconfigured {
		t.Fatalf("initial manager state = %q, want unconfigured before Run", got)
	}
	if got := store.RegistrationStatus().State; got != hoststatus.RegistrationStateUnconfigured {
		t.Fatalf("initial store state = %q, want unconfigured before Run", got)
	}
}
