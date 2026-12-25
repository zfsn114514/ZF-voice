package hostdata

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

const (
	testUploadSecret   = "test-upload-secret-0123456789abcdef"
	testServerID       = "019a0000-0000-7000-8000-000000000001"
	testChannelID      = "019a0000-0000-7000-8000-000000000002"
	testUserID         = "019a0000-0000-7000-8000-000000000003"
	testOtherUserID    = "019a0000-0000-7000-8000-000000000004"
	testOtherChannelID = "019a0000-0000-7000-8000-000000000005"
	testOtherServerID  = "019a0000-0000-7000-8000-000000000006"
	testChunkSize      = int64(filetransfer.MinChunkSize)
)

type fakeClock struct {
	mu sync.Mutex
	t  time.Time
}

func newFakeClock() *fakeClock {
	return &fakeClock{t: time.Date(2026, 12, 25, 10, 0, 0, 0, time.UTC)}
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

func (c *fakeClock) Set(t time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = t
}

type testEnv struct {
	t        *testing.T
	handler  http.Handler
	engine   *filetransfer.Engine
	clock    *fakeClock
	root     string
	secret   string
	serverID string
}

func newTestEnv(t *testing.T, mutate func(cfg *Config)) *testEnv {
	t.Helper()
	clock := newFakeClock()
	root := t.TempDir()
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	return newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
}

func newTestEnvFrom(t *testing.T, clock *fakeClock, engine *filetransfer.Engine, root, secret string, mutate func(cfg *Config)) *testEnv {
	t.Helper()
	cfg := Config{
		Engine:            engine,
		ServerID:          testServerID,
		UploadTokenSecret: secret,
		Clock:             clock.Now,
	}
	if mutate != nil {
		mutate(&cfg)
	}
	h, err := NewHandler(cfg)
	if err != nil {
		t.Fatalf("NewHandler: %v", err)
	}
	return &testEnv{
		t:        t,
		handler:  h,
		engine:   engine,
		clock:    clock,
		root:     root,
		secret:   secret,
		serverID: testServerID,
	}
}

func newTestUUID(t *testing.T) string {
	t.Helper()
	id, err := newUUIDv7(time.Now())
	if err != nil {
		t.Fatalf("newUUIDv7: %v", err)
	}
	return id
}

// uploadClaimsFor builds valid Worker-style claims bound to the test env.
func (e *testEnv) uploadClaimsFor(mutate func(c *uploadClaims)) uploadClaims {
	e.t.Helper()
	now := e.clock.Now().UTC().Unix()
	claims := uploadClaims{
		Typ:       uploadTokenType,
		ServerID:  e.serverID,
		ChannelID: testChannelID,
		UserID:    testUserID,
		MaxBytes:  filetransfer.MaxUploadBytes,
		ChunkSize: testChunkSize,
		Iat:       now,
		Exp:       now + 900,
		Jti:       newTestUUID(e.t),
	}
	if mutate != nil {
		mutate(&claims)
	}
	return claims
}

func (e *testEnv) token(mutate func(c *uploadClaims)) string {
	return signUploadClaims(e.t, e.secret, e.uploadClaimsFor(mutate))
}

// signUploadClaims mirrors control-plane/worker/src/routes/uploads.js
// issueUploadToken: base64url(JSON payload) + "." + base64url(HMAC-SHA256(
// secret, ASCII bytes of payloadPart)).
func signUploadClaims(t *testing.T, secret string, claims uploadClaims) string {
	t.Helper()
	payload, err := json.Marshal(claims)
	if err != nil {
		t.Fatalf("marshal claims: %v", err)
	}
	return signUploadPayload(secret, payload)
}

func signUploadPayload(secret string, payload []byte) string {
	payloadPart := base64.RawURLEncoding.EncodeToString(payload)
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte(payloadPart))
	return payloadPart + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func (e *testEnv) do(req *http.Request) *httptest.ResponseRecorder {
	rec := httptest.NewRecorder()
	e.handler.ServeHTTP(rec, req)
	return rec
}

func (e *testEnv) jsonRequest(method, path, token, idemKey string, body []byte) *http.Request {
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req := httptest.NewRequest(method, path, reader)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if idemKey != "" {
		req.Header.Set("Idempotency-Key", idemKey)
	}
	return req
}

func assertStandardHeaders(t *testing.T, rec *httptest.ResponseRecorder) {
	t.Helper()
	if got := rec.Header().Get("X-Protocol-Version"); got != "1" {
		t.Fatalf("X-Protocol-Version = %q, want 1", got)
	}
	if got := rec.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", got)
	}
	if got := rec.Header().Get("X-Content-Type-Options"); got != "nosniff" {
		t.Fatalf("X-Content-Type-Options = %q, want nosniff", got)
	}
	if got := rec.Header().Get("X-Request-Id"); !filetransfer.IsUUIDv7(got) {
		t.Fatalf("X-Request-Id = %q, want UUIDv7", got)
	}
	// Contract §1.10: every data-plane response carries these headers as
	// non-negative integers; Retry-After appears only on 429 responses and is
	// at least one second.
	for _, name := range []string{headerRateLimitLimit, headerRateLimitRemaining, headerRateLimitReset} {
		raw := rec.Header().Get(name)
		if raw == "" {
			t.Fatalf("%s header missing on status %d", name, rec.Code)
		}
		value, err := strconv.Atoi(raw)
		if err != nil || value < 0 {
			t.Fatalf("%s = %q, want non-negative integer", name, raw)
		}
	}
	retryAfter := rec.Header().Get(headerRetryAfter)
	if rec.Code == http.StatusTooManyRequests {
		seconds, err := strconv.Atoi(retryAfter)
		if err != nil || seconds < 1 {
			t.Fatalf("Retry-After = %q on 429, want integer >= 1", retryAfter)
		}
	} else if retryAfter != "" {
		t.Fatalf("unexpected Retry-After %q on status %d", retryAfter, rec.Code)
	}
}

type decodedError struct {
	Code      string            `json:"code"`
	Message   string            `json:"message"`
	RequestID string            `json:"requestId"`
	Details   map[string]string `json:"details"`
}

type decodedErrorEnvelope struct {
	Error decodedError `json:"error"`
}

func decodeErrorEnvelope(t *testing.T, rec *httptest.ResponseRecorder) decodedErrorEnvelope {
	t.Helper()
	assertStandardHeaders(t, rec)
	if got := rec.Header().Get("Content-Type"); got != contentTypeJSON {
		t.Fatalf("Content-Type = %q, want %q; body=%s", got, contentTypeJSON, rec.Body.String())
	}
	dec := json.NewDecoder(bytes.NewReader(rec.Body.Bytes()))
	dec.DisallowUnknownFields()
	var env decodedErrorEnvelope
	if err := dec.Decode(&env); err != nil {
		t.Fatalf("decode error envelope: %v; body=%s", err, rec.Body.String())
	}
	if err := dec.Decode(new(any)); err != io.EOF {
		t.Fatalf("error envelope has trailing data: %s", rec.Body.String())
	}
	if env.Error.Code == "" {
		t.Fatalf("error envelope missing code: %s", rec.Body.String())
	}
	if env.Error.Message == "" || len([]rune(env.Error.Message)) > maxErrorMessageLength {
		t.Fatalf("error message invalid length: %q", env.Error.Message)
	}
	if !filetransfer.IsUUIDv7(env.Error.RequestID) {
		t.Fatalf("error requestId = %q, want UUIDv7", env.Error.RequestID)
	}
	if headerID := rec.Header().Get("X-Request-Id"); headerID != env.Error.RequestID {
		t.Fatalf("X-Request-Id %q != body requestId %q", headerID, env.Error.RequestID)
	}
	return env
}

func assertAPIError(t *testing.T, rec *httptest.ResponseRecorder, wantStatus int, wantCode string) decodedErrorEnvelope {
	t.Helper()
	if rec.Code != wantStatus {
		t.Fatalf("status = %d, want %d; body=%s", rec.Code, wantStatus, rec.Body.String())
	}
	env := decodeErrorEnvelope(t, rec)
	if env.Error.Code != wantCode {
		t.Fatalf("error code = %q, want %q; body=%s", env.Error.Code, wantCode, rec.Body.String())
	}
	return env
}

func decodeStrictJSON(t *testing.T, data []byte, dst any) {
	t.Helper()
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		t.Fatalf("decode JSON: %v; body=%s", err, data)
	}
	if err := dec.Decode(new(any)); err != io.EOF {
		t.Fatalf("JSON response has trailing data: %s", data)
	}
}

func (e *testEnv) assertNoLeak(rec *httptest.ResponseRecorder, token string) {
	e.t.Helper()
	body := rec.Body.String()
	needles := []string{e.root, filepath.ToSlash(e.root), "objects/", "session.json", "chunk temporary file"}
	if e.secret != "" {
		needles = append(needles, e.secret)
	}
	if token != "" {
		needles = append(needles, token)
	}
	for _, needle := range needles {
		if needle != "" && strings.Contains(body, needle) {
			e.t.Fatalf("response leaks %q: %s", needle, body)
		}
	}
}

// testChunkBytes returns deterministic chunk content matching the engine test
// pattern. Chunk 0 starts with a valid PDF signature so application/pdf
// fixtures pass the default server-side binary signature check.
func testChunkBytes(index int, size int64) []byte {
	b := make([]byte, size)
	const pdfPrefix = "%PDF-1.4\n"
	for i := range b {
		if index == 0 && i < len(pdfPrefix) {
			b[i] = pdfPrefix[i]
			continue
		}
		b[i] = byte((uint64(index)*131 + uint64(i)*17 + 29) % 251)
	}
	return b
}

func testSHA256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

type testFile struct {
	total     int64
	chunkSize int64
	chunks    [][]byte
	hashes    []string
	sha256Hex string
}

func newTestFile(total, chunkSize int64) testFile {
	var content []byte
	var chunks [][]byte
	var hashes []string
	for index := int64(0); index*chunkSize < total; index++ {
		offset := index * chunkSize
		size := chunkSize
		if total-offset < size {
			size = total - offset
		}
		chunk := testChunkBytes(int(index), size)
		chunks = append(chunks, chunk)
		hashes = append(hashes, testSHA256Hex(chunk))
		content = append(content, chunk...)
	}
	return testFile{
		total:     total,
		chunkSize: chunkSize,
		chunks:    chunks,
		hashes:    hashes,
		sha256Hex: testSHA256Hex(content),
	}
}

func createBody(filename, mimeType string, total int64, sha256Hex string) []byte {
	body, err := json.Marshal(map[string]any{
		"filename":   filename,
		"mimeType":   mimeType,
		"totalBytes": total,
		"sha256Hex":  sha256Hex,
	})
	if err != nil {
		panic(err)
	}
	return body
}

func completeBody(filename, mimeType string, total int64, sha256Hex string) []byte {
	return createBody(filename, mimeType, total, sha256Hex)
}

func (e *testEnv) mustCreate(token, idemKey, filename, mimeType string, f testFile) filetransfer.UploadSession {
	e.t.Helper()
	rec := e.do(e.jsonRequest(http.MethodPost, "/v1/host/uploads", token, idemKey, createBody(filename, mimeType, f.total, f.sha256Hex)))
	if rec.Code != http.StatusCreated {
		e.t.Fatalf("create status = %d, want 201; body=%s", rec.Code, rec.Body.String())
	}
	assertStandardHeaders(e.t, rec)
	if got := rec.Header().Get("Content-Type"); got != contentTypeJSON {
		e.t.Fatalf("create Content-Type = %q", got)
	}
	var session filetransfer.UploadSession
	decodeStrictJSON(e.t, rec.Body.Bytes(), &session)
	return session
}

func (e *testEnv) chunkURL(sessionID string, index int) string {
	return fmt.Sprintf("/v1/host/uploads/%s/chunks/%d", sessionID, index)
}

func (e *testEnv) mustPutChunk(token, sessionID string, index int, chunk []byte, sha string) filetransfer.UploadChunkResult {
	e.t.Helper()
	req := httptest.NewRequest(http.MethodPut, e.chunkURL(sessionID, index), bytes.NewReader(chunk))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Chunk-Sha256", sha)
	rec := e.do(req)
	if rec.Code != http.StatusOK {
		e.t.Fatalf("chunk %d status = %d, want 200; body=%s", index, rec.Code, rec.Body.String())
	}
	assertStandardHeaders(e.t, rec)
	var result filetransfer.UploadChunkResult
	decodeStrictJSON(e.t, rec.Body.Bytes(), &result)
	return result
}

func (e *testEnv) mustComplete(token, idemKey, sessionID, filename, mimeType string, f testFile) filetransfer.UploadCompleteResult {
	e.t.Helper()
	body := completeBody(filename, mimeType, f.total, f.sha256Hex)
	rec := e.do(e.jsonRequest(http.MethodPost, "/v1/host/uploads/"+sessionID+"/complete", token, idemKey, body))
	if rec.Code != http.StatusOK {
		e.t.Fatalf("complete status = %d, want 200; body=%s", rec.Code, rec.Body.String())
	}
	assertStandardHeaders(e.t, rec)
	var result filetransfer.UploadCompleteResult
	decodeStrictJSON(e.t, rec.Body.Bytes(), &result)
	return result
}

// uploadTestFile runs the full upload flow and returns the committed result.
func (e *testEnv) uploadTestFile(token, filename, mimeType string, f testFile) filetransfer.UploadCompleteResult {
	e.t.Helper()
	session := e.mustCreate(token, newTestUUID(e.t), filename, mimeType, f)
	for i := len(f.chunks) - 1; i >= 0; i-- {
		e.mustPutChunk(token, session.UploadSessionID, i, f.chunks[i], f.hashes[i])
	}
	return e.mustComplete(token, newTestUUID(e.t), session.UploadSessionID, filename, mimeType, f)
}

type policyFunc func(ctx context.Context, op filetransfer.Operation, attachmentID, authorization string) (filetransfer.AccessRequest, error)

func (f policyFunc) AuthorizeAttachment(ctx context.Context, op filetransfer.Operation, attachmentID, authorization string) (filetransfer.AccessRequest, error) {
	return f(ctx, op, attachmentID, authorization)
}

func allowPolicy() AttachmentPolicy {
	return policyFunc(func(ctx context.Context, op filetransfer.Operation, attachmentID, authorization string) (filetransfer.AccessRequest, error) {
		return filetransfer.AccessRequest{Operation: op, AttachmentID: attachmentID}, nil
	})
}
