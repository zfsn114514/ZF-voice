package livekit

import (
	"archive/zip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func makeReleaseArchive(t *testing.T, name, body string) ([]byte, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "release.zip")
	file, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	writer := zip.NewWriter(file)
	entry, err := writer.Create(name)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := entry.Write([]byte(body)); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	return data, hex.EncodeToString(sum[:])
}

func TestInstallWindowsReleaseVerifiesAndInstallsExecutable(t *testing.T) {
	archive, digest := makeReleaseArchive(t, "release/livekit-server.exe", "test executable")
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(archive)
	}))
	defer server.Close()

	root := filepath.Join(t.TempDir(), "installed")
	path, err := InstallWindowsRelease(context.Background(), root, ReleaseAsset{
		Version: "v-test",
		URL:     "https://" + server.Listener.Addr().String(),
		SHA256:  digest,
	}, server.Client())
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != "test executable" {
		t.Fatalf("installed executable = %q", data)
	}
	if _, err := InstallWindowsRelease(context.Background(), root, ReleaseAsset{
		Version: "v-test",
		URL:     "https://" + server.Listener.Addr().String(),
		SHA256:  digest,
	}, server.Client()); err == nil {
		t.Fatal("expected duplicate version install to fail")
	}
}

func TestInstallWindowsReleaseRejectsDigestMismatch(t *testing.T) {
	archive, _ := makeReleaseArchive(t, "livekit-server.exe", "payload")
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write(archive)
	}))
	defer server.Close()

	_, err := InstallWindowsRelease(context.Background(), filepath.Join(t.TempDir(), "installed"), ReleaseAsset{
		Version: "v-test",
		URL:     "https://" + server.Listener.Addr().String(),
		SHA256:  "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	}, server.Client())
	if err == nil {
		t.Fatal("expected SHA-256 mismatch to fail")
	}
}

func TestInstallWindowsReleaseRejectsUnsafeVersionAndURL(t *testing.T) {
	root := filepath.Join(t.TempDir(), "installed")
	asset := ReleaseAsset{Version: "../escape", URL: "https://example.com/release.zip", SHA256: PinnedWindowsSHA256}
	if _, err := InstallWindowsRelease(context.Background(), root, asset, nil); err == nil {
		t.Fatal("expected unsafe version to fail")
	}
	asset.Version = "v-test"
	asset.URL = "http://example.com/release.zip"
	if _, err := InstallWindowsRelease(context.Background(), root, asset, nil); err == nil {
		t.Fatal("expected non-HTTPS URL to fail")
	}
}
