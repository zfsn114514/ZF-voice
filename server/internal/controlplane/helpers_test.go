package controlplane

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

const (
	testServerUUID  = "019a0000-0000-7000-8000-000000000003"
	testEnrollToken = "enroll-token-0123456789abcdef-SECRET"
	testHostToken   = "host-token-0123456789abcdef-SECRET"
	testRequestID   = "019a0000-0000-7000-8000-000000000001"
)

var uuid7TestRe = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)

// capturedRequest is a deep-enough copy of an inbound test request; it is sent
// over a channel so handler and test goroutines synchronize cleanly.
type capturedRequest struct {
	Method string
	Path   string
	Header http.Header
	Body   []byte
}

func captureRequest(r *http.Request) capturedRequest {
	body, _ := io.ReadAll(r.Body)
	return capturedRequest{
		Method: r.Method,
		Path:   r.URL.Path,
		Header: r.Header.Clone(),
		Body:   body,
	}
}

func fixedTestNow() time.Time {
	return time.Date(2026, 12, 25, 8, 5, 0, 123456789, time.UTC)
}

// newTestClient builds a Client for an httptest URL using the explicit
// loopback-test escape hatch.
func newTestClient(t *testing.T, baseURL string, mutate func(*ClientOptions)) *Client {
	t.Helper()
	opts := ClientOptions{
		BaseURL:               baseURL,
		AllowInsecureLoopback: true,
		Now:                   fixedTestNow,
	}
	if mutate != nil {
		mutate(&opts)
	}
	client, err := NewClient(opts)
	if err != nil {
		t.Fatalf("NewClient(%q): %v", baseURL, err)
	}
	return client
}

// uuid7Millis extracts the 48-bit Unix millisecond timestamp of a UUIDv7.
func uuid7Millis(t *testing.T, id string) int64 {
	t.Helper()
	if !uuid7TestRe.MatchString(id) {
		t.Fatalf("not a UUIDv7: %q", id)
	}
	hexText := strings.ReplaceAll(id, "-", "")
	ms, err := strconv.ParseUint(hexText[:12], 16, 64)
	if err != nil {
		t.Fatalf("parse UUIDv7 timestamp %q: %v", id, err)
	}
	return int64(ms)
}

func decodeJSONMap(t *testing.T, body []byte) map[string]json.RawMessage {
	t.Helper()
	var out map[string]json.RawMessage
	if err := json.Unmarshal(body, &out); err != nil {
		t.Fatalf("decode JSON object %q: %v", string(body), err)
	}
	return out
}

func writeRawJSON(w http.ResponseWriter, status int, body string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = io.WriteString(w, body)
}

func writeJSONPayload(t *testing.T, w http.ResponseWriter, status int, payload any) {
	t.Helper()
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(payload); err != nil {
		t.Errorf("encode test response: %v", err)
	}
}

func writeAPIErrorResponse(t *testing.T, w http.ResponseWriter, status int, code, message string) {
	t.Helper()
	w.Header().Set("X-Request-Id", testRequestID)
	writeJSONPayload(t, w, status, map[string]any{
		"error": map[string]any{
			"code":      code,
			"message":   message,
			"requestId": testRequestID,
		},
	})
}

func intPtr(v int) *int { return &v }

func validEnrollPayload() map[string]any {
	return map[string]any{
		"serverId":           testServerUUID,
		"hostToken":          testHostToken,
		"hostTokenExpiresAt": "2026-12-25T09:00:00Z",
		"livekitUrl":         "wss://voice.example.com",
		"iceServers": []map[string]any{
			{"urls": []string{"stun:stun.example.com:3478"}},
		},
	}
}

func validHeartbeatPayload(nextHeartbeatSeconds int) map[string]any {
	return map[string]any{
		"serverId":             testServerUUID,
		"status":               "online",
		"nextHeartbeatSeconds": nextHeartbeatSeconds,
		"serverTime":           "2026-12-25T08:05:00Z",
	}
}

// lockedBuffer is a concurrency-safe io.Writer for capturing slog output.
type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

// eventually polls cond until it is true or a short deadline expires.
func eventually(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if cond() {
			return
		}
		time.Sleep(2 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

func waitForRun(t *testing.T, done <-chan error) error {
	t.Helper()
	select {
	case err := <-done:
		return err
	case <-time.After(5 * time.Second):
		t.Fatal("manager Run did not return in time")
		return fmt.Errorf("unreachable")
	}
}
