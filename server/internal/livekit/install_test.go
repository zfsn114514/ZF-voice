package livekit

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

func makeTestArchive(t *testing.T, name string, payload []byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	entry, err := zw.Create(name)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := entry.Write(payload); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestInstallerDownloadsVerifiesAndInstalls(t *testing.T) {
	payload := []byte("fake-livekit-executable")
	archive := makeTestArchive(t, "release/livekit-server.exe", payload)
	sum := sha256.Sum256(archive)

	client := &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
		if req.URL.Scheme != "https" {
			t.Fatalf("request scheme = %q, want https", req.URL.Scheme)
		}
		return &http.Response{
			StatusCode: http.StatusOK,
			Status:     "200 OK",
			Body:       io.NopCloser(bytes.NewReader(archive)),
			Header:     make(http.Header),
			Request:    req,
		}, nil
	})}

	root := t.TempDir()
	release := Release{
		Version:     "test",
		GOOS:        "windows",
		GOARCH:      "amd64",
		AssetName:   "test.zip",
		DownloadURL: "https://example.invalid/test.zip",
		SHA256:      hex.EncodeToString(sum[:]),
		BinaryName:  "livekit-server.exe",
	}
	path, err := (Installer{Client: client}).Install(context.Background(), root, release)
	if err != nil {
		t.Fatalf("Install() error = %v", err)
	}
	if filepath.Base(path) != release.BinaryName {
		t.Fatalf("installed path = %q", path)
	}
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, payload) {
		t.Fatalf("installed payload = %q, want %q", got, payload)
	}
}

func TestInstallerRejectsChecksumMismatch(t *testing.T) {
	archive := makeTestArchive(t, "livekit-server.exe", []byte("binary"))
	client := &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
		return &http.Response{
			StatusCode: http.StatusOK,
			Status:     "200 OK",
			Body:       io.NopCloser(bytes.NewReader(archive)),
			Header:     make(http.Header),
			Request:    req,
		}, nil
	})}
	release := Release{
		Version:     "test",
		DownloadURL: "https://example.invalid/test.zip",
		SHA256:      strings.Repeat("0", 64),
		BinaryName:  "livekit-server.exe",
	}
	if _, err := (Installer{Client: client}).Install(context.Background(), t.TempDir(), release); err == nil {
		t.Fatal("Install() accepted a checksum mismatch")
	}
}

func TestInstallerRejectsNonHTTPSURL(t *testing.T) {
	release := Release{
		Version:     "test",
		DownloadURL: "http://example.invalid/test.zip",
		SHA256:      strings.Repeat("0", 64),
		BinaryName:  "livekit-server.exe",
	}
	if _, err := (Installer{}).Install(context.Background(), t.TempDir(), release); err == nil {
		t.Fatal("Install() accepted an HTTP URL")
	}
}

func TestValidateReleaseRejectsPathTraversal(t *testing.T) {
	release := Release{
		Version:    "../outside",
		SHA256:     strings.Repeat("a", 64),
		BinaryName: "livekit-server.exe",
	}
	if err := validateRelease(release); err == nil {
		t.Fatal("validateRelease() accepted path traversal")
	}
}
