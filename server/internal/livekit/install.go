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
	maxArchiveBytes = 128 << 20
	maxBinaryBytes  = 128 << 20
)

// Installer downloads a pinned upstream archive, verifies its SHA-256 digest,
// and extracts only the expected executable into an immutable version folder.
type Installer struct {
	Client *http.Client
}

// Install downloads and installs the pinned release beneath root. The returned
// path points to the versioned executable. Existing version folders are kept
// intact so an active process is never overwritten in place.
func (i Installer) Install(ctx context.Context, root string, release Release) (string, error) {
	if err := validateRelease(release); err != nil {
		return "", err
	}
	if err := os.MkdirAll(root, 0o700); err != nil {
		return "", fmt.Errorf("create LiveKit root: %w", err)
	}

	versionDir := filepath.Join(root, "versions", "v"+release.Version)
	binaryPath := filepath.Join(versionDir, release.BinaryName)
	if info, err := os.Stat(binaryPath); err == nil && info.Mode().IsRegular() {
		return binaryPath, nil
	} else if err != nil && !errors.Is(err, os.ErrNotExist) {
		return "", fmt.Errorf("inspect installed LiveKit binary: %w", err)
	}

	client := i.Client
	if client == nil {
		client = &http.Client{
			Timeout: 5 * time.Minute,
			CheckRedirect: func(req *http.Request, via []*http.Request) error {
				if req.URL.Scheme != "https" {
					return errors.New("LiveKit download redirect must use HTTPS")
				}
				if len(via) >= 5 {
					return errors.New("too many LiveKit download redirects")
				}
				return nil
			},
		}
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, release.DownloadURL, nil)
	if err != nil {
		return "", fmt.Errorf("create LiveKit download request: %w", err)
	}
	if req.URL.Scheme != "https" {
		return "", errors.New("LiveKit download URL must use HTTPS")
	}
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("download LiveKit: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("download LiveKit: unexpected HTTP status %s", resp.Status)
	}
	if resp.Request != nil && resp.Request.URL.Scheme != "https" {
		return "", errors.New("LiveKit download ended on a non-HTTPS URL")
	}
	if resp.Request != nil && resp.Request.URL.Scheme != "https" {
		return "", errors.New("LiveKit download ended on a non-HTTPS URL")
	}

	archiveFile, err := os.CreateTemp(root, ".livekit-*.zip")
	if err != nil {
		return "", fmt.Errorf("create temporary LiveKit archive: %w", err)
	}
	archivePath := archiveFile.Name()
	defer os.Remove(archivePath)

	hash := sha256.New()
	written, copyErr := io.Copy(io.MultiWriter(archiveFile, hash), io.LimitReader(resp.Body, maxArchiveBytes+1))
	closeErr := archiveFile.Close()
	if copyErr != nil {
		return "", fmt.Errorf("save LiveKit archive: %w", copyErr)
	}
	if closeErr != nil {
		return "", fmt.Errorf("close LiveKit archive: %w", closeErr)
	}
	if written == 0 || written > maxArchiveBytes {
		return "", fmt.Errorf("LiveKit archive size %d is outside the allowed range", written)
	}
	actualDigest := hex.EncodeToString(hash.Sum(nil))
	if !strings.EqualFold(actualDigest, release.SHA256) {
		return "", fmt.Errorf("LiveKit archive SHA-256 mismatch: got %s", actualDigest)
	}

	if err := os.MkdirAll(filepath.Dir(versionDir), 0o700); err != nil {
		return "", fmt.Errorf("create LiveKit versions directory: %w", err)
	}
	stagingDir, err := os.MkdirTemp(filepath.Dir(versionDir), ".livekit-install-*")
	if err != nil {
		return "", fmt.Errorf("create LiveKit staging directory: %w", err)
	}
	defer os.RemoveAll(stagingDir)

	if err := extractExecutable(archivePath, stagingDir, release.BinaryName); err != nil {
		return "", err
	}
	if err := os.Chmod(filepath.Join(stagingDir, release.BinaryName), 0o700); err != nil {
		return "", fmt.Errorf("set LiveKit executable permissions: %w", err)
	}
	if err := os.Rename(stagingDir, versionDir); err != nil {
		if info, statErr := os.Stat(binaryPath); statErr == nil && info.Mode().IsRegular() {
			return binaryPath, nil
		}
		return "", fmt.Errorf("commit LiveKit installation: %w", err)
	}
	return binaryPath, nil
}

func validateRelease(release Release) error {
	if release.Version == "" || strings.ContainsAny(release.Version, "/\\") {
		return errors.New("invalid LiveKit release version")
	}
	if release.BinaryName == "" || filepath.Base(release.BinaryName) != release.BinaryName {
		return errors.New("invalid LiveKit executable name")
	}
	if len(release.SHA256) != sha256.Size*2 {
		return errors.New("invalid LiveKit SHA-256 digest")
	}
	if _, err := hex.DecodeString(release.SHA256); err != nil {
		return errors.New("invalid LiveKit SHA-256 digest")
	}
	return nil
}

func extractExecutable(archivePath, destinationDir, binaryName string) error {
	reader, err := zip.OpenReader(archivePath)
	if err != nil {
		return fmt.Errorf("open LiveKit ZIP archive: %w", err)
	}
	defer reader.Close()

	var selected *zip.File
	for _, entry := range reader.File {
		if filepath.Base(filepath.FromSlash(entry.Name)) == binaryName {
			if selected != nil {
				return fmt.Errorf("LiveKit archive contains multiple %s entries", binaryName)
			}
			if entry.FileInfo().IsDir() || !entry.Mode().IsRegular() {
				return fmt.Errorf("LiveKit archive entry %s is not a regular file", entry.Name)
			}
			selected = entry
		}
	}
	if selected == nil {
		return fmt.Errorf("LiveKit archive does not contain %s", binaryName)
	}
	if selected.UncompressedSize64 == 0 || selected.UncompressedSize64 > maxBinaryBytes {
		return fmt.Errorf("LiveKit executable size %d is outside the allowed range", selected.UncompressedSize64)
	}

	src, err := selected.Open()
	if err != nil {
		return fmt.Errorf("open LiveKit executable in archive: %w", err)
	}
	defer src.Close()

	dstPath := filepath.Join(destinationDir, binaryName)
	dst, err := os.OpenFile(dstPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o700)
	if err != nil {
		return fmt.Errorf("create staged LiveKit executable: %w", err)
	}
	n, copyErr := io.Copy(dst, io.LimitReader(src, maxBinaryBytes+1))
	closeErr := dst.Close()
	if copyErr != nil {
		return fmt.Errorf("extract LiveKit executable: %w", copyErr)
	}
	if closeErr != nil {
		return fmt.Errorf("close staged LiveKit executable: %w", closeErr)
	}
	if n == 0 || n > maxBinaryBytes || uint64(n) != selected.UncompressedSize64 {
		return errors.New("extracted LiveKit executable size does not match archive metadata")
	}
	return nil
}
