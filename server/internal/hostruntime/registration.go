package hostruntime

import (
	"context"
	"log/slog"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/controlplane"
	"github.com/zfsn114514/ZF-voice/server/internal/livekit"
)

// resolvedHostServerID returns the server UUIDv7 the direct-to-host data plane
// must bind upload tokens to. Explicit configuration wins; otherwise the
// credentials persisted by a previous enrollment (DPAPI in service mode) are
// consulted. It returns "" when the host has never been enrolled.
func resolvedHostServerID(cfg config.Config, serviceMode string) string {
	if cfg.ControlPlaneServerID != "" {
		return cfg.ControlPlaneServerID
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	creds, ok, err := newHostCredentialStore(serviceMode).Load(ctx)
	if err != nil || !ok {
		return ""
	}
	return creds.ServerID
}

// newRegistrationManager builds the control-plane enrollment/heartbeat manager
// when ZFVOICE_CONTROL_PLANE_URL is configured. It returns (nil, nil) when
// registration is not configured, leaving the honest "unconfigured" status.
func newRegistrationManager(
	cfg config.Config,
	store controlplane.StatusStore,
	tracker *livekit.StatusTracker,
	serviceMode string,
) (*controlplane.Manager, error) {
	if cfg.ControlPlaneURL == "" {
		return nil, nil
	}
	client, err := controlplane.NewClient(controlplane.ClientOptions{
		BaseURL: cfg.ControlPlaneURL,
		Logger:  slog.Default(),
	})
	if err != nil {
		return nil, err
	}
	var health controlplane.HealthSource
	if tracker != nil {
		health = controlplane.HealthSourceFunc(func(context.Context) controlplane.HealthSnapshot {
			status := tracker.LiveKitStatus()
			return controlplane.HealthSnapshot{LivekitHealthy: status.Health.Ready}
		})
	}
	return controlplane.NewManager(controlplane.ManagerConfig{
		Client:          client,
		ServerID:        cfg.ControlPlaneServerID,
		HostToken:       cfg.ControlPlaneHostToken,
		EnrollmentToken: cfg.EnrollmentToken,
		LiveKitURL:      cfg.LiveKitPublicURL,
		PublicHost:      cfg.PublicHost,
		HealthSource:    health,
		StatusStore:     store,
		CredentialStore: newHostCredentialStore(serviceMode),
		Logger:          slog.Default(),
	})
}
