package livekit

// Release is the pinned upstream LiveKit Server release used by the host installer.
type Release struct {
	Version     string
	GOOS        string
	GOARCH      string
	AssetName   string
	DownloadURL string
	SHA256      string
	BinaryName  string
}

// PinnedRelease returns the reviewed Windows AMD64 release manifest.
// Update this manifest only after reviewing the upstream release and asset digest.
func PinnedRelease() Release {
	return Release{
		Version:     "1.14.1",
		GOOS:        "windows",
		GOARCH:      "amd64",
		AssetName:   "livekit_1.14.1_windows_amd64.zip",
		DownloadURL: "https://github.com/livekit/livekit/releases/download/v1.14.1/livekit_1.14.1_windows_amd64.zip",
		SHA256:      "e97e314cde8907ed0a99aebca43f569f9e1ddb0a04e995c37bd04c4acf202734",
		BinaryName:  "livekit-server.exe",
	}
}
