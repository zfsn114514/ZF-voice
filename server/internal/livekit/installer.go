package livekit

import (
	"context"
	"errors"
	"net/http"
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
	if !strings.HasPrefix(asset.Version, "v") || len(asset.Version) < 2 {
		return "", errors.New("invalid LiveKit release version")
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
