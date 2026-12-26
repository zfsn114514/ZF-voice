//go:build windows

package hostruntime

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/livekit"
	"github.com/zfsn114514/ZF-voice/server/internal/secretstore"
)

type storedCredentials struct {
	APIKey    string `json:"api_key"`
	APISecret string `json:"api_secret"`
}

// Run starts the local management API and supervises the pinned LiveKit
// process. LiveKit credentials are DPAPI-protected under the LocalSystem
// service profile; the generated YAML is kept inside the ACL-protected folder.
// A LiveKit startup or supervision failure is reported through host.status
// while the management API remains alive for diagnostics and retries.
func Run(ctx context.Context, cfg config.Config, version string) error {
	// ZFVOICE_LIVEKIT_EXTERNAL=1 runs the host without supervising a local
	// LiveKit process: media is served by an already deployed node (for example
	// the one behind an existing wss:// endpoint) while this process only
	// registers with the control plane, heartbeats and serves the data plane.
	if liveKitExternal() {
		return runWithSupervisor(ctx, cfg, version, "windows-service", nil)
	}
	return runWithSupervisor(ctx, cfg, version, "windows-service", runLiveKitWithTracker)
}

// liveKitExternal reports whether the media node is managed outside this host.
func liveKitExternal() bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv("ZFVOICE_LIVEKIT_EXTERNAL"))) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}

func runLiveKit(ctx context.Context) error {
	return runLiveKitWithTracker(ctx, nil)
}

func runLiveKitWithTracker(ctx context.Context, tracker *livekit.StatusTracker) error {
	secretPath, err := secretstore.DefaultPath()
	if err != nil {
		return err
	}
	secureDir := filepath.Dir(secretPath)

	credentials, err := loadOrCreateCredentials()
	if err != nil {
		return err
	}
	yamlConfig, err := (livekit.DefaultServerConfig(credentials)).Render()
	if err != nil {
		return err
	}
	configPath := filepath.Join(secureDir, "livekit.yaml")
	if info, statErr := os.Lstat(configPath); statErr == nil && !info.Mode().IsRegular() {
		return errors.New("LiveKit configuration path is not a regular file")
	} else if statErr != nil && !errors.Is(statErr, os.ErrNotExist) {
		return fmt.Errorf("inspect LiveKit configuration: %w", statErr)
	}
	if err := os.WriteFile(configPath, yamlConfig, 0o600); err != nil {
		return fmt.Errorf("write protected LiveKit configuration: %w", err)
	}

	installRoot := filepath.Join(secureDir, "LiveKit")
	executable := filepath.Join(installRoot, "versions", livekit.PinnedWindowsVersion, "livekit-server.exe")
	if info, statErr := os.Lstat(executable); statErr == nil {
		if !info.Mode().IsRegular() {
			return errors.New("installed LiveKit executable is not a regular file")
		}
	} else if errors.Is(statErr, os.ErrNotExist) {
		if _, err := livekit.InstallWindowsRelease(ctx, installRoot, livekit.PinnedWindowsAsset(), nil); err != nil {
			return fmt.Errorf("install pinned LiveKit release: %w", err)
		}
	} else {
		return fmt.Errorf("inspect installed LiveKit executable: %w", statErr)
	}

	process, err := livekit.NewProcessManager(livekit.ProcessConfig{
		Executable: executable,
		Args:       []string{"--config", configPath},
		Dir:        filepath.Dir(executable),
		LogPath:    filepath.Join(secureDir, "livekit.log"),
	})
	if err != nil {
		return err
	}
	unregisterForceStop := registerLiveKitForceStop(process)
	defer unregisterForceStop()
	policy := livekit.DefaultRestartPolicy()
	policy.Probe = &livekit.HealthProbe{URL: livekit.DefaultHealthURL}
	return livekit.SuperviseWithStatus(ctx, process, policy, tracker)
}

// loadOrCreateCredentials returns the LiveKit API credentials used to render
// livekit.yaml. ZFVOICE_LIVEKIT_API_KEY / ZFVOICE_LIVEKIT_API_SECRET take
// precedence so a self-hosted node can be pinned to the credentials the control
// plane signs media tokens with; the values are then persisted through DPAPI so
// the service keeps the same identity on later starts without the environment.
func loadOrCreateCredentials() (livekit.Credentials, error) {
	if envKey := strings.TrimSpace(os.Getenv("ZFVOICE_LIVEKIT_API_KEY")); envKey != "" {
		envSecret := strings.TrimSpace(os.Getenv("ZFVOICE_LIVEKIT_API_SECRET"))
		if envSecret == "" {
			return livekit.Credentials{}, errors.New("ZFVOICE_LIVEKIT_API_SECRET is required when ZFVOICE_LIVEKIT_API_KEY is set")
		}
		if len(envKey) < 3 || len(envKey) > 128 || strings.ContainsAny(envKey, " \t\r\n:") {
			return livekit.Credentials{}, errors.New("ZFVOICE_LIVEKIT_API_KEY is not a valid API key")
		}
		// LiveKit requires at least 32 bytes of secret material.
		if len(envSecret) < 32 {
			return livekit.Credentials{}, errors.New("ZFVOICE_LIVEKIT_API_SECRET must be at least 32 bytes")
		}
		credentials := livekit.Credentials{APIKey: envKey, APISecret: envSecret}
		if data, err := json.Marshal(storedCredentials{APIKey: credentials.APIKey, APISecret: credentials.APISecret}); err == nil {
			// Best effort: a console-mode run may be unable to write the
			// LocalSystem DPAPI blob, which must not block startup.
			_ = secretstore.SaveDefault(data)
		}
		return credentials, nil
	}

	data, err := secretstore.LoadDefault()
	if err == nil {
		var stored storedCredentials
		if err := json.Unmarshal(data, &stored); err != nil {
			return livekit.Credentials{}, fmt.Errorf("decode protected LiveKit credentials: %w", err)
		}
		return livekit.Credentials{APIKey: stored.APIKey, APISecret: stored.APISecret}, nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return livekit.Credentials{}, fmt.Errorf("load protected LiveKit credentials: %w", err)
	}

	credentials, err := livekit.GenerateCredentials()
	if err != nil {
		return livekit.Credentials{}, err
	}
	data, err = json.Marshal(storedCredentials{APIKey: credentials.APIKey, APISecret: credentials.APISecret})
	if err != nil {
		return livekit.Credentials{}, fmt.Errorf("encode LiveKit credentials: %w", err)
	}
	if err := secretstore.SaveDefault(data); err != nil {
		return livekit.Credentials{}, fmt.Errorf("persist protected LiveKit credentials: %w", err)
	}
	return credentials, nil
}
