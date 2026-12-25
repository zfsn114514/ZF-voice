//go:build windows

package hostruntime

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/host"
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
func Run(ctx context.Context, cfg config.Config, version string) error {
	runCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	apiErr := make(chan error, 1)
	livekitErr := make(chan error, 1)
	go func() { apiErr <- host.Run(runCtx, cfg, version, host.WithServiceMode("windows-service")) }()
	go func() { livekitErr <- runLiveKit(runCtx) }()

	select {
	case err := <-apiErr:
		cancel()
		<-livekitErr
		return err
	case err := <-livekitErr:
		cancel()
		<-apiErr
		if errors.Is(err, context.Canceled) {
			return nil
		}
		return err
	case <-ctx.Done():
		cancel()
		<-apiErr
		<-livekitErr
		return nil
	}
}

func runLiveKit(ctx context.Context) error {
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
	policy := livekit.DefaultRestartPolicy()
	policy.Probe = &livekit.HealthProbe{URL: livekit.DefaultHealthURL}
	return livekit.Supervise(ctx, process, policy)
}

func loadOrCreateCredentials() (livekit.Credentials, error) {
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
