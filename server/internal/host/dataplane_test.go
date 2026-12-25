package host

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/config"
	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

const testServerID = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9a0b"

// writeSelfSignedCert writes a short-lived self-signed certificate for
// 127.0.0.1 to dir and returns the certificate and key file paths.
func writeSelfSignedCert(t *testing.T, dir string) (string, string) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "zfvoice-host-test"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, pub, priv)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	certPath := filepath.Join(dir, "data.crt")
	keyPath := filepath.Join(dir, "data.key")
	if err := os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}), 0o600); err != nil {
		t.Fatal(err)
	}
	return certPath, keyPath
}

func dataPlaneConfig(t *testing.T) config.Config {
	t.Helper()
	certPath, keyPath := writeSelfSignedCert(t, t.TempDir())
	return config.Config{
		ListenAddr:           freeLoopbackAddr(t),
		PipeName:             testPipeEndpoint(t),
		DataListenAddr:       freeLoopbackAddr(t),
		DataRootDir:          t.TempDir(),
		UploadTokenSecret:    strings.Repeat("k", 32),
		DataTLSCertFile:      certPath,
		DataTLSKeyFile:       keyPath,
		ControlPlaneServerID: testServerID,
	}
}

func TestRunServesHTTPSDataPlaneAndStops(t *testing.T) {
	cfg := dataPlaneConfig(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- Run(ctx, cfg, "test") }()

	httpsClient := &http.Client{
		Timeout: 2 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS12},
		},
	}
	dataURL := "https://" + cfg.DataListenAddr + "/v1/host/uploads"
	var lastErr error
	deadline := time.Now().Add(3 * time.Second)
	for {
		req, _ := http.NewRequest(http.MethodPost, dataURL, strings.NewReader("{}"))
		req.Header.Set("Content-Type", "application/json")
		resp, err := httpsClient.Do(req)
		if err == nil {
			_ = resp.Body.Close()
			// No Authorization header: the upload endpoint must reject the
			// caller with the JSON error envelope, never serve data.
			if resp.StatusCode != http.StatusUnauthorized {
				t.Fatalf("unauthenticated data-plane request status = %d, want 401", resp.StatusCode)
			}
			if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "application/json") {
				t.Fatalf("data-plane error content type = %q, want application/json", ct)
			}
			break
		}
		lastErr = err
		if time.Now().After(deadline) {
			t.Fatalf("data plane did not start: %v", lastErr)
		}
		time.Sleep(20 * time.Millisecond)
	}

	// The data-plane port must not speak cleartext HTTP. Go's TLS listener
	// answers a plaintext request with a 400 handshake notice and closes the
	// connection; it must never serve an API response such as 401.
	plainClient := &http.Client{Timeout: 2 * time.Second}
	if resp, err := plainClient.Get("http://" + cfg.DataListenAddr + "/v1/host/uploads"); err == nil {
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("plain HTTP request to data plane returned status %d, want TLS handshake rejection", resp.StatusCode)
		}
	}

	// The loopback health listener still only exposes health endpoints.
	healthClient := &http.Client{Timeout: time.Second}
	resp, err := healthClient.Get("http://" + cfg.ListenAddr + "/healthz")
	if err != nil {
		t.Fatalf("health endpoint: %v", err)
	}
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("health status = %d", resp.StatusCode)
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("host did not stop after context cancellation")
	}

	// After Run returns the data-plane listener is closed.
	if c, err := net.DialTimeout("tcp", cfg.DataListenAddr, 300*time.Millisecond); err == nil {
		_ = c.Close()
		t.Fatal("data-plane listener still accepting connections after Run returned")
	}
}

func TestRunCleansUpExpiredUploadSessions(t *testing.T) {
	cfg := dataPlaneConfig(t)

	// Persist an upload session that is already expired relative to the real
	// clock used by host.Run, so the periodic cleanup goroutine must reclaim it.
	past := time.Now().Add(-48 * time.Hour)
	seedEngine, err := filetransfer.NewEngine(filetransfer.Config{
		RootDir: cfg.DataRootDir,
		Clock:   func() time.Time { return past },
	})
	if err != nil {
		t.Fatal(err)
	}
	total := int64(10)
	session, err := seedEngine.CreateSession(context.Background(), filetransfer.CreateRequest{
		ServerID:   testServerID,
		ChannelID:  "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9a0c",
		UploaderID: "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9a0d",
		Filename:   "notes.txt",
		MimeType:   "text/plain",
		TotalBytes: &total,
		TTL:        time.Hour,
	})
	if err != nil {
		t.Fatalf("seed upload session: %v", err)
	}
	payload := "0123456789"
	chunkSum := sha256.Sum256([]byte(payload))
	if _, err := seedEngine.WriteChunk(
		context.Background(),
		session.UploadSessionID,
		0,
		hex.EncodeToString(chunkSum[:]),
		strings.NewReader(payload),
	); err != nil {
		t.Fatalf("seed upload chunk: %v", err)
	}
	chunkDir := filepath.Join(cfg.DataRootDir, "uploads", session.UploadSessionID, "chunks")
	if _, err := os.Stat(chunkDir); err != nil {
		t.Fatalf("seeded chunk directory missing: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- Run(ctx, cfg, "test", WithDataPlaneCleanupInterval(10*time.Millisecond))
	}()

	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := os.Stat(chunkDir); errors.Is(err, os.ErrNotExist) {
			break
		}
		if time.Now().After(deadline) {
			cancel()
			t.Fatal("expired upload session chunks were not cleaned up")
		}
		time.Sleep(20 * time.Millisecond)
	}

	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("host did not stop after context cancellation")
	}
}

func TestRunReconcilesDataVolumeAtStartup(t *testing.T) {
	cfg := dataPlaneConfig(t)
	strayID := "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9a11"
	orphanID := "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9a12"
	strayDir := filepath.Join(cfg.DataRootDir, "uploads", strayID)
	if err := os.MkdirAll(filepath.Join(strayDir, "chunks"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(strayDir, "chunks", "0.part"), []byte("stale"), 0o600); err != nil {
		t.Fatal(err)
	}
	orphanObject := filepath.Join(cfg.DataRootDir, "objects", orphanID)
	if err := os.MkdirAll(filepath.Dir(orphanObject), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(orphanObject, []byte("orphan"), 0o600); err != nil {
		t.Fatal(err)
	}
	metaTemp := filepath.Join(cfg.DataRootDir, "metadata", orphanID+".json.tmp")
	if err := os.MkdirAll(filepath.Dir(metaTemp), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(metaTemp, []byte("temp"), 0o600); err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- Run(ctx, cfg, "test") }()

	healthClient := &http.Client{Timeout: time.Second}
	deadline := time.Now().Add(3 * time.Second)
	for {
		resp, err := healthClient.Get("http://" + cfg.ListenAddr + "/healthz")
		if err == nil {
			_ = resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				break
			}
		}
		if time.Now().After(deadline) {
			cancel()
			t.Fatal("host did not start")
		}
		time.Sleep(20 * time.Millisecond)
	}
	// Reconciliation runs before any listener is bound, so once the health
	// endpoint answers every seeded crash leftover must already be gone.
	for _, path := range []string{strayDir, orphanObject, metaTemp} {
		if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
			cancel()
			t.Fatalf("startup reconcile leftover still exists at %s (err=%v)", path, err)
		}
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run() error = %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("host did not stop after context cancellation")
	}
}

func TestRunRejectsInvalidDataPlaneConfigWithoutBinding(t *testing.T) {
	cases := []struct {
		name    string
		mutate  func(t *testing.T, cfg *config.Config)
		wantErr string
	}{
		{
			name: "missing root",
			mutate: func(t *testing.T, cfg *config.Config) {
				cfg.DataRootDir = ""
			},
			wantErr: "ZFVOICE_DATA_ROOT",
		},
		{
			name: "short upload token secret",
			mutate: func(t *testing.T, cfg *config.Config) {
				cfg.UploadTokenSecret = "too-short"
			},
			wantErr: "ZFVOICE_UPLOAD_TOKEN_SECRET",
		},
		{
			name: "missing tls files",
			mutate: func(t *testing.T, cfg *config.Config) {
				cfg.DataTLSCertFile = ""
				cfg.DataTLSKeyFile = ""
			},
			wantErr: "ZFVOICE_DATA_TLS_CERT",
		},
		{
			name: "unreadable tls keypair",
			mutate: func(t *testing.T, cfg *config.Config) {
				cfg.DataTLSCertFile = filepath.Join(t.TempDir(), "missing.crt")
				cfg.DataTLSKeyFile = filepath.Join(t.TempDir(), "missing.key")
			},
			wantErr: "TLS keypair",
		},
		{
			name: "missing server id",
			mutate: func(t *testing.T, cfg *config.Config) {
				cfg.ControlPlaneServerID = ""
			},
			wantErr: "ZFVOICE_SERVER_ID",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := dataPlaneConfig(t)
			tc.mutate(t, &cfg)
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			err := Run(ctx, cfg, "test")
			if err == nil {
				t.Fatal("Run succeeded with invalid data-plane configuration")
			}
			if !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("Run error = %q, want it to contain %q", err, tc.wantErr)
			}
			for _, addr := range []string{cfg.ListenAddr, cfg.DataListenAddr} {
				if c, dialErr := net.DialTimeout("tcp", addr, 200*time.Millisecond); dialErr == nil {
					_ = c.Close()
					t.Fatalf("listener %s accepted a connection despite configuration failure", addr)
				}
			}
		})
	}
}

func TestRunDataPlaneDisabledByDefault(t *testing.T) {
	if testing.Short() {
		t.Skip("starts a host process")
	}
	cfg := config.Config{
		ListenAddr: freeLoopbackAddr(t),
		PipeName:   testPipeEndpoint(t),
	}
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	err := Run(ctx, cfg, "test")
	if err != nil && !errors.Is(err, context.DeadlineExceeded) {
		// Run returns nil on clean context cancellation.
		t.Fatalf("Run() error = %v", err)
	}
}
