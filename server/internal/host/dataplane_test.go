package host

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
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

// signHostTestToken mirrors the Worker token encoding for tests: base64url
// JSON payload + "." + base64url(HMAC-SHA256(secret, payloadPart)).
func signHostTestToken(t *testing.T, secret string, payload any) string {
	t.Helper()
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal token payload: %v", err)
	}
	payloadPart := base64.RawURLEncoding.EncodeToString(raw)
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte(payloadPart))
	return payloadPart + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func TestRunInstallsDefaultDownloadTokenPolicy(t *testing.T) {
	cfg := dataPlaneConfig(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- Run(ctx, cfg, "test") }()

	httpsClient := &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS12},
		},
	}
	baseURL := "https://" + cfg.DataListenAddr
	uploadURL := baseURL + "/v1/host/uploads"

	// Wait until the data plane accepts TLS connections.
	deadline := time.Now().Add(5 * time.Second)
	for {
		resp, err := httpsClient.Get(uploadURL)
		if err == nil {
			_ = resp.Body.Close()
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("data plane did not start: %v", err)
		}
		time.Sleep(20 * time.Millisecond)
	}

	const (
		channelID    = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9b05"
		userID       = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9b06"
		createIdem   = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9b01"
		completeIdem = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9b02"
		uploadJti    = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9b03"
		downloadJti  = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9b04"
		content      = "hello world!"
	)
	contentBytes := []byte(content)
	sum := sha256.Sum256(contentBytes)
	contentHex := hex.EncodeToString(sum[:])
	now := time.Now().UTC().Unix()

	uploadToken := signHostTestToken(t, cfg.UploadTokenSecret, map[string]any{
		"typ":       "zfvoice-upload-v1",
		"serverId":  testServerID,
		"channelId": channelID,
		"userId":    userID,
		"maxBytes":  int64(5000000000),
		"chunkSize": int64(1048576),
		"iat":       now,
		"exp":       now + 900,
		"jti":       uploadJti,
	})
	mustDo := func(method, url string, body []byte, headers map[string]string) (*http.Response, []byte) {
		t.Helper()
		var reader *bytes.Reader
		if body == nil {
			reader = bytes.NewReader(nil)
		} else {
			reader = bytes.NewReader(body)
		}
		req, err := http.NewRequest(method, url, reader)
		if err != nil {
			t.Fatalf("new request: %v", err)
		}
		for k, v := range headers {
			req.Header.Set(k, v)
		}
		resp, err := httpsClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s: %v", method, url, err)
		}
		defer func() { _ = resp.Body.Close() }()
		respBody, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatalf("read %s %s response: %v", method, url, err)
		}
		return resp, respBody
	}

	metaBody := []byte(`{"filename":"hello.txt","mimeType":"text/plain","totalBytes":12,"sha256Hex":"` + contentHex + `"}`)
	createResp, createBody := mustDo(http.MethodPost, uploadURL, metaBody, map[string]string{
		"Authorization":   "Bearer " + uploadToken,
		"Content-Type":    "application/json",
		"Idempotency-Key": createIdem,
	})
	if createResp.StatusCode != http.StatusCreated {
		cancel()
		t.Fatalf("create upload status = %d; body=%s", createResp.StatusCode, createBody)
	}
	var session struct {
		UploadSessionID string `json:"uploadSessionId"`
	}
	if err := json.Unmarshal(createBody, &session); err != nil || session.UploadSessionID == "" {
		cancel()
		t.Fatalf("decode create response: %v (%s)", err, createBody)
	}

	putResp, putBody := mustDo(http.MethodPut, uploadURL+"/"+session.UploadSessionID+"/chunks/0", contentBytes, map[string]string{
		"Authorization":  "Bearer " + uploadToken,
		"X-Chunk-Sha256": contentHex,
	})
	if putResp.StatusCode != http.StatusOK {
		cancel()
		t.Fatalf("put chunk status = %d; body=%s", putResp.StatusCode, putBody)
	}

	completeResp, completeBody := mustDo(http.MethodPost, uploadURL+"/"+session.UploadSessionID+"/complete", metaBody, map[string]string{
		"Authorization":   "Bearer " + uploadToken,
		"Content-Type":    "application/json",
		"Idempotency-Key": completeIdem,
	})
	if completeResp.StatusCode != http.StatusOK {
		cancel()
		t.Fatalf("complete upload status = %d; body=%s", completeResp.StatusCode, completeBody)
	}
	var completed struct {
		AttachmentID string `json:"attachmentId"`
	}
	if err := json.Unmarshal(completeBody, &completed); err != nil || completed.AttachmentID == "" {
		cancel()
		t.Fatalf("decode complete response: %v (%s)", err, completeBody)
	}
	attachmentURL := baseURL + "/v1/host/attachments/" + completed.AttachmentID

	makeDownloadToken := func(mutate func(map[string]any)) string {
		claims := map[string]any{
			"typ":          "zfvoice-download-v1",
			"attachmentId": completed.AttachmentID,
			"serverId":     testServerID,
			"channelId":    channelID,
			"uploaderId":   userID,
			"userId":       userID,
			"iat":          now,
			"exp":          now + 300,
			"jti":          downloadJti,
		}
		if mutate != nil {
			mutate(claims)
		}
		return signHostTestToken(t, cfg.UploadTokenSecret, claims)
	}
	validToken := makeDownloadToken(nil)

	// The default policy authorizes a query-parameter download token.
	getResp, getBody := mustDo(http.MethodGet, attachmentURL+"?download_token="+validToken, nil, map[string]string{
		"Range": "bytes=0-4",
	})
	if getResp.StatusCode != http.StatusPartialContent {
		cancel()
		t.Fatalf("token download status = %d; body=%s", getResp.StatusCode, getBody)
	}
	if string(getBody) != "hello" {
		cancel()
		t.Fatalf("token download body = %q, want %q", getBody, "hello")
	}
	if got := getResp.Header.Get("Content-Range"); got != "bytes 0-4/12" {
		cancel()
		t.Fatalf("Content-Range = %q, want bytes 0-4/12", got)
	}

	// Same token in the Authorization header also works.
	bearerResp, bearerBody := mustDo(http.MethodGet, attachmentURL, nil, map[string]string{
		"Authorization": "Bearer " + validToken,
	})
	if bearerResp.StatusCode != http.StatusOK || string(bearerBody) != content {
		cancel()
		t.Fatalf("bearer download status = %d body = %q", bearerResp.StatusCode, bearerBody)
	}

	// Missing credentials, expired tokens and wrongly signed tokens fail closed.
	noAuthResp, _ := mustDo(http.MethodGet, attachmentURL, nil, nil)
	if noAuthResp.StatusCode != http.StatusUnauthorized {
		cancel()
		t.Fatalf("unauthenticated download status = %d, want 401", noAuthResp.StatusCode)
	}
	expiredToken := makeDownloadToken(func(c map[string]any) {
		c["iat"] = now - 400
		c["exp"] = now - 100
	})
	expiredResp, expiredBody := mustDo(http.MethodGet, attachmentURL+"?download_token="+expiredToken, nil, nil)
	if expiredResp.StatusCode != http.StatusUnauthorized || !strings.Contains(string(expiredBody), `"expired"`) {
		cancel()
		t.Fatalf("expired download status = %d; body=%s", expiredResp.StatusCode, expiredBody)
	}
	wrongSecretToken := signHostTestToken(t, strings.Repeat("s", 32), map[string]any{
		"typ":          "zfvoice-download-v1",
		"attachmentId": completed.AttachmentID,
		"serverId":     testServerID,
		"channelId":    channelID,
		"uploaderId":   userID,
		"userId":       userID,
		"iat":          now,
		"exp":          now + 300,
		"jti":          downloadJti,
	})
	wrongSecretResp, _ := mustDo(http.MethodGet, attachmentURL+"?download_token="+wrongSecretToken, nil, nil)
	if wrongSecretResp.StatusCode != http.StatusUnauthorized {
		cancel()
		t.Fatalf("wrong-secret download status = %d, want 401", wrongSecretResp.StatusCode)
	}

	// A download token never authorizes DELETE: the download_token query
	// parameter is download-only (400) and the Bearer form has the wrong token
	// type for DELETE (403). The attachment remains either way.
	queryDeleteResp, queryDeleteBody := mustDo(http.MethodDelete, attachmentURL+"?download_token="+validToken, nil, nil)
	if queryDeleteResp.StatusCode != http.StatusBadRequest {
		cancel()
		t.Fatalf("query token delete status = %d, want 400; body=%s", queryDeleteResp.StatusCode, queryDeleteBody)
	}
	bearerDeleteResp, bearerDeleteBody := mustDo(http.MethodDelete, attachmentURL, nil, map[string]string{
		"Authorization": "Bearer " + validToken,
	})
	if bearerDeleteResp.StatusCode != http.StatusForbidden {
		cancel()
		t.Fatalf("bearer download token delete status = %d, want 403; body=%s", bearerDeleteResp.StatusCode, bearerDeleteBody)
	}
	stillThereResp, _ := mustDo(http.MethodGet, attachmentURL+"?download_token="+validToken, nil, nil)
	if stillThereResp.StatusCode != http.StatusOK {
		cancel()
		t.Fatalf("attachment missing after rejected delete: status=%d", stillThereResp.StatusCode)
	}

	// A Worker-issued delete token (zfvoice-delete-v1, same claim shape, sent
	// as Authorization: Bearer from the X-Attachment-Delete-Token header)
	// authorizes exactly one DELETE of the bound attachment.
	const deleteJti = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9b09"
	deleteToken := signHostTestToken(t, cfg.UploadTokenSecret, map[string]any{
		"typ":          "zfvoice-delete-v1",
		"attachmentId": completed.AttachmentID,
		"serverId":     testServerID,
		"channelId":    channelID,
		"uploaderId":   userID,
		"userId":       userID,
		"iat":          now,
		"exp":          now + 300,
		"jti":          deleteJti,
	})
	deleteResp, deleteBody := mustDo(http.MethodDelete, attachmentURL, nil, map[string]string{
		"Authorization": "Bearer " + deleteToken,
	})
	if deleteResp.StatusCode != http.StatusNoContent {
		cancel()
		t.Fatalf("delete token status = %d, want 204; body=%s", deleteResp.StatusCode, deleteBody)
	}
	goneResp, goneBody := mustDo(http.MethodGet, attachmentURL+"?download_token="+validToken, nil, nil)
	if goneResp.StatusCode != http.StatusNotFound {
		cancel()
		t.Fatalf("download after delete status = %d, want 404; body=%s", goneResp.StatusCode, goneBody)
	}
	repeatResp, repeatBody := mustDo(http.MethodDelete, attachmentURL, nil, map[string]string{
		"Authorization": "Bearer " + deleteToken,
	})
	if repeatResp.StatusCode != http.StatusNotFound {
		cancel()
		t.Fatalf("repeated delete status = %d, want 404; body=%s", repeatResp.StatusCode, repeatBody)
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

func TestRunReplaysIdempotentCreateAcrossRestart(t *testing.T) {
	if testing.Short() {
		t.Skip("starts a host process")
	}
	cfg := dataPlaneConfig(t)
	httpsClient := &http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{InsecureSkipVerify: true, MinVersion: tls.VersionTLS12},
		},
	}

	const (
		channelID = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9c05"
		userID    = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9c06"
		uploadJti = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9c03"
		idemKey   = "0190a5b0-1c2d-7e3f-8a4b-5c6d7e8f9c04"
	)
	content := []byte("hello world!")
	sum := sha256.Sum256(content)
	now := time.Now().UTC().Unix()
	token := signHostTestToken(t, cfg.UploadTokenSecret, map[string]any{
		"typ":       "zfvoice-upload-v1",
		"serverId":  testServerID,
		"channelId": channelID,
		"userId":    userID,
		"maxBytes":  int64(5000000000),
		"chunkSize": int64(1048576),
		"iat":       now,
		"exp":       now + 900,
		"jti":       uploadJti,
	})
	createBody := func(filename string) []byte {
		t.Helper()
		raw, err := json.Marshal(map[string]any{
			"filename":   filename,
			"mimeType":   "text/plain",
			"totalBytes": int64(len(content)),
			"sha256Hex":  hex.EncodeToString(sum[:]),
		})
		if err != nil {
			t.Fatalf("marshal create body: %v", err)
		}
		return raw
	}
	// start launches a host process over cfg's data root and returns its
	// data-plane base URL plus a stop function.
	start := func() (string, func()) {
		t.Helper()
		runCfg := cfg
		runCfg.ListenAddr = freeLoopbackAddr(t)
		runCfg.PipeName = testPipeEndpoint(t)
		runCfg.DataListenAddr = freeLoopbackAddr(t)
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan error, 1)
		go func() { done <- Run(ctx, runCfg, "test") }()
		baseURL := "https://" + runCfg.DataListenAddr
		deadline := time.Now().Add(5 * time.Second)
		for {
			resp, err := httpsClient.Get(baseURL + "/v1/host/uploads")
			if err == nil {
				_ = resp.Body.Close()
				break
			}
			if time.Now().After(deadline) {
				cancel()
				t.Fatalf("host data plane did not start: %v", err)
			}
			time.Sleep(20 * time.Millisecond)
		}
		stop := func() {
			t.Helper()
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
		return baseURL, stop
	}
	postCreate := func(baseURL string, body []byte) (*http.Response, []byte) {
		t.Helper()
		req, err := http.NewRequest(http.MethodPost, baseURL+"/v1/host/uploads", bytes.NewReader(body))
		if err != nil {
			t.Fatalf("new create request: %v", err)
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Idempotency-Key", idemKey)
		resp, err := httpsClient.Do(req)
		if err != nil {
			t.Fatalf("create request: %v", err)
		}
		defer resp.Body.Close()
		raw, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatalf("read create response: %v", err)
		}
		return resp, raw
	}

	// First host process executes the create and persists the response.
	base1, stop1 := start()
	resp1, body1 := postCreate(base1, createBody("note.txt"))
	if resp1.StatusCode != http.StatusCreated {
		stop1()
		t.Fatalf("first create status = %d; body=%s", resp1.StatusCode, body1)
	}
	if got := resp1.Header.Get("Idempotency-Replayed"); got != "" {
		stop1()
		t.Fatalf("first create Idempotency-Replayed = %q, want empty", got)
	}
	var session filetransfer.UploadSession
	if err := json.Unmarshal(body1, &session); err != nil || !filetransfer.IsUUIDv7(session.UploadSessionID) {
		stop1()
		t.Fatalf("decode first create: %v; body=%s", err, body1)
	}
	stop1()

	idempotencyDir := filepath.Join(cfg.DataRootDir, "idempotency")
	entries, err := os.ReadDir(idempotencyDir)
	if err != nil {
		t.Fatalf("read persisted idempotency directory: %v", err)
	}
	if len(entries) != 1 {
		t.Fatalf("persisted idempotency files = %d, want 1", len(entries))
	}

	// Second host process over the same data root replays the stored 201
	// response for the identical Idempotency-Key and request body.
	base2, stop2 := start()
	resp2, body2 := postCreate(base2, createBody("note.txt"))
	if resp2.StatusCode != http.StatusCreated {
		stop2()
		t.Fatalf("replay after restart status = %d; body=%s", resp2.StatusCode, body2)
	}
	if got := resp2.Header.Get("Idempotency-Replayed"); got != "true" {
		stop2()
		t.Fatalf("replay after restart Idempotency-Replayed = %q, want true", got)
	}
	if !bytes.Equal(body1, body2) {
		stop2()
		t.Fatalf("replay body differs after restart:/nfirst: %s\nreplay: %s", body1, body2)
	}
	if entries, err := os.ReadDir(idempotencyDir); err != nil || len(entries) != 1 {
		stop2()
		t.Fatalf("persisted idempotency files after replay = %d (err=%v), want 1", len(entries), err)
	}

	// Reusing the key with a different body still conflicts after restart.
	resp3, body3 := postCreate(base2, createBody("other.txt"))
	if resp3.StatusCode != http.StatusConflict || !strings.Contains(string(body3), "idempotency_conflict") {
		stop2()
		t.Fatalf("conflict after restart status = %d; body=%s", resp3.StatusCode, body3)
	}
	stop2()
}
