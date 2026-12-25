package livekit

import (
	"context"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
)

const (
	PinnedWindowsVersion = "v1.14.1"
	PinnedWindowsURL     = "https://github.com/livekit/livekit/releases/download/v1.14.1/livekit_1.14.1_windows_amd64.zip"
	PinnedWindowsSHA256  = "e97e314cde8907ed0a99aebca43f569f9e1ddb0a04e995c37bd04c4acf202734"
)

type ReleaseAsset struct {
	Version string
	URL     string
	SHA256  string
}

func PinnedWindowsAsset() ReleaseAsset {
	return ReleaseAsset{Version: PinnedWindowsVersion, URL: PinnedWindowsURL, SHA256: PinnedWindowsSHA256}
}

// InstallWindowsRelease adapts pinned release metadata to the shared installer.
func InstallWindowsRelease(ctx context.Context, root string, asset ReleaseAsset, client *http.Client) (string, error) {
	if !filepath.IsAbs(root) {
		return "", errors.New("LiveKit install root must be an absolute path")
	}
	if !strings.HasPrefix(asset.Version, "v") || len(asset.Version) < 2 || strings.ContainsAny(asset.Version, `/\\:`) {
		return "", errors.New("invalid LiveKit release version")
	}
	if _, err := os.Stat(filepath.Join(root, "versions", strings.TrimPrefix(asset.Version, "v"))); err == nil {
		return "", errors.New("LiveKit release version is already installed")
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", err
	}
	return (Installer{Client: client}).Install(ctx, root, Release{
		Version:     strings.TrimPrefix(asset.Version, "v"),
		GOOS:        "windows",
		GOARCH:      "amd64",
		AssetName:   "livekit_" + asset.Version + "_windows_amd64.zip",
		DownloadURL: asset.URL,
		SHA256:      asset.SHA256,
		BinaryName:  "livekit-server.exe",
	})
}
