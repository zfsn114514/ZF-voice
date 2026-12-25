package livekit

import (
	"archive/zip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	PinnedWindowsVersion = "v1.14.1"
	PinnedWindowsURL     = "https://github.com/livekit/livekit/releases/download/v1.14.1/livekit_1.14.1_windows_amd64.zip"
	PinnedWindowsSHA256  = "e97e314cde8907ed0a99aebca43f569f9e1ddb0a04e995c37bd04c4acf202734"
	maxReleaseBytes      = 250 << 20
	maxBinaryBytes       = 500 << 20
)

type ReleaseAsset struct {
	Version string
	URL     string
	SHA256  string
}

func PinnedWindowsAsset() ReleaseAsset {
	return ReleaseAsset{Version: PinnedWindowsVersion, URL: PinnedWindowsURL, SHA256: PinnedWindowsSHA256}
}

// InstallWindowsRelease downloads a pinned ZIP, verifies its SHA-256, and
// atomically installs only livekit-server.exe into a version-isolated folder.
func InstallWindowsRelease(ctx context.Context, root string, asset ReleaseAsset, client *http.Client) (string, error) {
	if !filepath.IsAbs(root) {
		return "", errors.New("LiveKit install root must be an absolute path")
	}
	if asset.Version == "" || strings.ContainsAny(asset.Version, `/\\:`) || asset.Version == "." || asset.Version == ".." {
		return "", errors.New("invalid LiveKit release version")
	}
	if !strings.HasPrefix(asset.URL, "https://") {
		return "", errors.New("LiveKit release URL must use HTTPS")
	}
	expected, err := hex.DecodeString(asset.SHA256)
	if err != nil || len(expected) != sha256.Size {
		return "", errors.New("LiveKit release SHA-256 must be 64 hexadecimal characters")
	}
	if client == nil {
		client = &http.Client{Timeout: 5 * time.Minute}
	}

	if err := os.MkdirAll(root, 0o700); err != nil {
		return "", fmt.Errorf("create LiveKit install root: %w", err)
	}
	destination := filepath.Join(root, asset.Version)
	if _, err := os.Stat(destination); err == nil {
		return "", fmt.Errorf("LiveKit version %s is already installed", asset.Version)
	} else if !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("inspect LiveKit destination: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, asset.URL, nil)
	if err != nil {
		return "", fmt.Errorf("create LiveKit download request: %w", err)
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("download LiveKit release: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("download LiveKit release: HTTP %d", resp.StatusCode)
	}
	if resp.ContentLength > maxReleaseBytes {
		return "", errors.New("LiveKit release archive exceeds download size limit")
	}

	archiveFile, err := os.CreateTemp(root, ".livekit-download-*.zip")
	if err != nil {
		return "", fmt.Errorf("create temporary archive: %w", err)
	}
	archivePath := archiveFile.Name()
	defer os.Remove(archivePath)

	hash := sha256.New()
	written, copyErr := io.Copy(io.MultiWriter(archiveFile, hash), io.LimitReader(resp.Body, maxReleaseBytes+1))
	closeErr := archiveFile.Close()
	if copyErr != nil {
		return "", fmt.Errorf("save LiveKit release archive: %w", copyErr)
	}
	if closeErr != nil {
		return "", fmt.Errorf("close LiveKit release archive: %w", closeErr)
	}
	if written > maxReleaseBytes {
		return "", errors.New("LiveKit release archive exceeds download size limit")
	}
	if !strings.EqualFold(hex.EncodeToString(hash.Sum(nil)), asset.SHA256) {
		return "", errors.New("LiveKit release SHA-256 mismatch")
	}

	reader, err := zip.OpenReader(archivePath)
	if err != nil {
		return "", fmt.Errorf("open LiveKit release archive: %w", err)
	}
	defer reader.Close()

	var executable *zip.File
	for _, entry := range reader.File {
		if filepath.Base(filepath.Clean(filepath.FromSlash(entry.Name))) != "livekit-server.exe" {
			continue
		}
		if executable != nil {
			return "", errors.New("LiveKit archive contains duplicate executable entries")
		}
		if entry.FileInfo().IsDir() || entry.UncompressedSize64 > maxBinaryBytes {
			return "", errors.New("LiveKit executable entry is invalid or too large")
		}
		executable = entry
	}
	if executable == nil {
		return "", errors.New("LiveKit executable was not found in the release archive")
	}

	staging, err := os.MkdirTemp(root, ".livekit-install-*")
	if err != nil {
		return "", fmt.Errorf("create LiveKit staging directory: %w", err)
	}
	defer os.RemoveAll(staging)

	source, err := executable.Open()
	if err != nil {
		return "", fmt.Errorf("open LiveKit executable in archive: %w", err)
	}
	targetPath := filepath.Join(staging, "livekit-server.exe")
	target, err := os.OpenFile(targetPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o700)
	if err != nil {
		_ = source.Close()
		return "", fmt.Errorf("create staged LiveKit executable: %w", err)
	}
	copied, copyErr := io.Copy(target, io.LimitReader(source, maxBinaryBytes+1))
	sourceCloseErr := source.Close()
	targetCloseErr := target.Close()
	if copyErr != nil {
		return "", fmt.Errorf("extract LiveKit executable: %w", copyErr)
	}
	if sourceCloseErr != nil {
		return "", fmt.Errorf("close archived LiveKit executable: %w", sourceCloseErr)
	}
	if targetCloseErr != nil {
		return "", fmt.Errorf("close staged LiveKit executable: %w", targetCloseErr)
	}
	if copied > maxBinaryBytes || uint64(copied) != executable.UncompressedSize64 {
		return "", errors.New("extracted LiveKit executable size does not match archive metadata")
	}
	if err := os.Rename(staging, destination); err != nil {
		return "", fmt.Errorf("commit LiveKit installation: %w", err)
	}
	return filepath.Join(destination, "livekit-server.exe"), nil
}
