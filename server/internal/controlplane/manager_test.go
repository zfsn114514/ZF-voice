package controlplane

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
)

// statusRecorder captures every RegistrationStatus published through Set.
type statusRecorder struct {
	mu     sync.Mutex
	states []hoststatus.RegistrationStatus
}

func (r *statusRecorder) Set(status hoststatus.RegistrationStatus) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.states = append(r.states, status)
}

func (r *statusRecorder) snapshot() []hoststatus.RegistrationStatus {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make([]hoststatus.RegistrationStatus, len(r.states))
	copy(out, r.states)
	return out
}

func (r *statusRecorder) last() (hoststatus.RegistrationStatus, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.states) == 0 {
		return hoststatus.RegistrationStatus{}, false
	}
	return r.states[len(r.states)-1], true
}

func (r *statusRecorder) lastState() string {
	last, ok := r.last()
	if !ok {
		return ""
	}
	return last.State
}

func (r *statusRecorder) stateSequence() []string {
	states := r.snapshot()
	out := make([]string, len(states))
	for i, status := range states {
		out[i] = status.State
	}
	return out
}

// waitRecorder records every requested delay and returns immediately (unless
// ctx is already done oneshot).
type waitRecorder struct {
	mu    sync.Mutex
	waits []time.Duration
}

func (w *waitRecorder) wait(ctx context.Context, d time.Duration) error {
	w.mu.Lock()
	w.waits = append(w.waits, d)
	w.mu.Unlock()
	select {
	case <-ctx.Done():
		return ctx.Err()
	default:
		return nil
	}
}

func (w *waitRecorder) snapshot() []time.Duration {
	w.mu.Lock()
	defer w.mu.Unlock()
	out := make([]time.Duration, len(w.waits))
	copy(out, w.waits)
	return out
}

// gateWait records the requested delay and blocks until ctx is done or the
// gate channel is closed, which lets a test hold the manager between requests.
type gateWait struct {
	mu    sync.Mutex
	waits []time.Duration
	gate  chan struct{}
}

func newGateWait() *gateWait {
	return &gateWait{gate: make(chan struct{})}
}

func (g *gateWait) wait(ctx context.Context, d time.Duration) error {
	g.mu.Lock()
	g.waits = append(g.waits, d)
	g.mu.Unlock()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-g.gate:
		return nil
	}
}

func (g *gateWait) snapshot() []time.Duration {
	g.mu.Lock()
	defer g.mu.Unlock()
	out := make([]time.Duration, len(g.waits))
	copy(out, g.waits)
	return out
}

func startManagerRun(ctx context.Context, m *Manager) <-chan error {
	done := make(chan error, 1)
	go func() { done <- m.Run(ctx) }()
	return done
}

func nextCaptured(t *testing.T, ch <-chan capturedRequest) capturedRequest {
	t.Helper()
	select {
	case req := <-ch:
		return req
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for captured request")
		return capturedRequest{}
	}
}

func inRange(value, low, high time.Duration) bool {
	return value >= low && value <= high
}

func TestNewManagerValidation(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	if _, err := NewManager(ManagerConfig{}); err == nil {
		t.Fatal("NewManager without Client must fail")
	}
	if _, err := NewManager(ManagerConfig{Client: client, ServerID: testServerUUID}); err == nil {
		t.Fatal("ServerID without HostToken must fail")
	}
	if _, err := NewManager(ManagerConfig{Client: client, HostToken: testHostToken}); err == nil {
		t.Fatal("HostToken without ServerID must fail")
	}

	tests := []struct {
		name         string
		interval     time.Duration
		attempts     int
		wantInterval time.Duration
		wantAttempts int
	}{
		{name: "defaults", interval: 0, attempts: 0, wantInterval: DefaultHeartbeatInterval, wantAttempts: defaultMaxEnrollAttempts},
		{name: "below minimum clamped", interval: 100 * time.Millisecond, attempts: 1, wantInterval: MinHeartbeatInterval, wantAttempts: 1},
		{name: "above maximum clamped", interval: time.Hour, attempts: 99, wantInterval: MaxHeartbeatInterval, wantAttempts: maxEnrollAttemptsLimit},
		{name: "in range preserved", interval: 20 * time.Second, attempts: 2, wantInterval: 20 * time.Second, wantAttempts: 2},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			m, err := NewManager(ManagerConfig{
				Client:            client,
				HeartbeatInterval: tc.interval,
				MaxEnrollAttempts: tc.attempts,
			})
			if err != nil {
				t.Fatalf("NewManager: %v", err)
			}
			if m.cfg.HeartbeatInterval != tc.wantInterval {
				t.Errorf("HeartbeatInterval = %v, want %v", m.cfg.HeartbeatInterval, tc.wantInterval)
			}
			if m.cfg.MaxEnrollAttempts != tc.wantAttempts {
				t.Errorf("MaxEnrollAttempts = %d, want %d", m.cfg.MaxEnrollAttempts, tc.wantAttempts)
			}
			if status := m.Status(); status.State != hoststatus.RegistrationStateUnconfigured || status.Registered {
				t.Errorf("initial Status() = %+v, want unconfigured", status)
			}
			if m.ServerID() != "" {
				t.Errorf("initial ServerID() = %q, want empty", m.ServerID())
			}
		})
	}
}

func TestManagerUnconfiguredStaysOffline(t *testing.T) {
	var requests atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()

	recorder := &statusRecorder{}
	m, err := NewManager(ManagerConfig{
		Client:      newTestClient(t, srv.URL, nil),
		StatusStore: recorder,
		Wait:        (&waitRecorder{}).wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := startManagerRun(ctx, m)
	eventually(t, "unconfigured status published", func() bool {
		states := recorder.stateSequence()
		return len(states) >= 1 && states[len(states)-1] == hoststatus.RegistrationStateUnconfigured
	})
	last, _ := recorder.last()
	if last.Registered || last.ServerID != "" {
		t.Fatalf("unconfigured status = %+v", last)
	}
	if got := requests.Load(); got != 0 {
		t.Fatalf("unconfigured manager sent %d requests, want 0", got)
	}
	if got := m.Status(); got.State != hoststatus.RegistrationStateUnconfigured || got.Registered {
		t.Fatalf("Status() = %+v, want unconfigured", got)
	}
	if got := m.ServerID(); got != "" {
		t.Fatalf("ServerID() = %q, want empty", got)
	}
	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("Run after cancel = %v, want nil", err)
	}
	if got := requests.Load(); got != 0 {
		t.Fatalf("unconfigured manager sent %d requests after shutdown, want 0", got)
	}
}

func TestManagerUnconfiguredWorksWithHoststatusMemoryStore(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	store := hoststatus.NewMemoryRegistrationStore()
	m, err := NewManager(ManagerConfig{
		Client:      newTestClient(t, srv.URL, nil),
		StatusStore: store,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := startManagerRun(ctx, m)
	// Give Run a moment to reach its unconfigured wait, then verify the
	// hoststatus store remained honestly unconfigured.
	time.Sleep(20 * time.Millisecond)
	status := store.RegistrationStatus()
	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("Run after cancel = %v, want nil", err)
	}
	if status.State != hoststatus.RegistrationStateUnconfigured || status.Registered {
		t.Fatalf("hoststatus store = %+v, want unconfigured", status)
	}
}

func TestManagerEnrollSuccessSavesCredentialsAndHeartbeats(t *testing.T) {
	var enrollCalls, heartbeatCalls atomic.Int32
	heartbeatRequests := make(chan capturedRequest, 8)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/v1/servers/register":
			enrollCalls.Add(1)
			req := captureRequest(r)
			if got := req.Header.Get("Authorization"); got != "Bearer "+testEnrollToken {
				t.Errorf("enroll Authorization = %q, want EnrollmentBearer", got)
			}
			if req.Header.Get("Idempotency-Key") == "" {
				t.Error("enroll request missing Idempotency-Key")
			}
			var body map[string]any
			if err := json.Unmarshal(req.Body, &body); err != nil {
				t.Errorf("decode enroll body: %v", err)
			}
			if body["livekitUrl"] != "wss://voice.example.com" || body["publicHost"] != "voice.example.com" {
				t.Errorf("enroll body = %v", body)
			}
			writeJSONPayload(t, w, http.StatusOK, validEnrollPayload())
		case r.Method == http.MethodPost && r.URL.Path == "/v1/servers/"+testServerUUID+"/heartbeat":
			heartbeatCalls.Add(1)
			req := captureRequest(r)
			if got := req.Header.Get("Authorization"); got != "Bearer "+testHostToken {
				t.Errorf("heartbeat Authorization = %q, want HostBearer", got)
			}
			heartbeatRequests <- req
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusInternalServerError)
		}
	}))
	defer srv.Close()

	store := NewMemoryCredentialStore()
	recorder := &statusRecorder{}
	waiter := newGateWait()
	m, err := NewManager(ManagerConfig{
		Client:          newTestClient(t, srv.URL, nil),
		EnrollmentToken: testEnrollToken,
		LiveKitURL:      "wss://voice.example.com",
		PublicHost:      "voice.example.com",
		HealthSource: HealthSourceFunc(func(context.Context) HealthSnapshot {
			return HealthSnapshot{LivekitHealthy: true, OnlineUsers: intPtr(3), ActiveRooms: intPtr(2)}
		}),
		StatusStore:     recorder,
		CredentialStore: store,
		Wait:            waiter.wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := startManagerRun(ctx, m)
	eventually(t, "enroll, registered status and first heartbeat", func() bool {
		return recorder.lastState() == hoststatus.RegistrationStateRegistered &&
			enrollCalls.Load() == 1 && heartbeatCalls.Load() >= 1 && len(waiter.snapshot()) >= 1
	})

	hb := nextCaptured(t, heartbeatRequests)
	hbBody := decodeJSONMap(t, hb.Body)
	if string(hbBody["livekitHealthy"]) != "true" || string(hbBody["onlineUsers"]) != "3" || string(hbBody["activeRooms"]) != "2" {
		t.Errorf("heartbeat body = %s", string(hb.Body))
	}

	saved, ok, err := store.Load(context.Background())
	if err != nil || !ok {
		t.Fatalf("store.Load = (%+v, %v, %v), want saved credentials", saved, ok, err)
	}
	if saved.ServerID != testServerUUID || saved.HostToken != testHostToken {
		t.Errorf("saved credentials = {%s, %s, %v}", saved.ServerID, saved.HostToken, saved.HostTokenExpiresAt)
	}
	if !saved.HostTokenExpiresAt.Equal(time.Date(2026, 12, 25, 9, 0, 0, 0, time.UTC)) {
		t.Errorf("saved HostTokenExpiresAt = %v", saved.HostTokenExpiresAt)
	}

	states := recorder.stateSequence()
	if len(states) < 3 || states[0] != hoststatus.RegistrationStateRegistering || states[1] != hoststatus.RegistrationStateRegistered {
		t.Fatalf("status sequence = %v, want registering -> registered -> registered", states)
	}
	current := m.Status()
	if current.State != hoststatus.RegistrationStateRegistered || !current.Registered || current.ServerID != testServerUUID || current.Reason != "" {
		t.Errorf("Status() = %+v", current)
	}
	if got := m.ServerID(); got != testServerUUID {
		t.Errorf("ServerID() = %q, want %q", got, testServerUUID)
	}
	if waits := waiter.snapshot(); len(waits) != 1 || waits[0] != 30*time.Second {
		t.Errorf("waits = %v, want [30s]", waits)
	}
	if got := m.enrollmentTokenValue(); got != "" {
		t.Error("enrollment token must be cleared after a successful enrollment")
	}

	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("Run after cancel = %v, want nil", err)
	}
	if got := enrollCalls.Load(); got != 1 {
		t.Errorf("enroll calls = %d, want 1", got)
	}
}

func TestManagerReusesStoredCredentialsAndSkipsEnroll(t *testing.T) {
	var enrollCalls, heartbeatCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/servers/register":
			enrollCalls.Add(1)
			writeJSONPayload(t, w, http.StatusOK, validEnrollPayload())
		case "/v1/servers/" + testServerUUID + "/heartbeat":
			if got := r.Header.Get("Authorization"); got != "Bearer "+testHostToken {
				t.Errorf("heartbeat Authorization = %q, want stored HostBearer", got)
			}
			heartbeatCalls.Add(1)
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	store := NewMemoryCredentialStore()
	expiry := time.Date(2026, 12, 25, 9, 0, 0, 0, time.UTC)
	if err := store.Save(context.Background(), Credentials{ServerID: testServerUUID, HostToken: testHostToken, HostTokenExpiresAt: expiry}); err != nil {
		t.Fatalf("store.Save: %v", err)
	}
	recorder := &statusRecorder{}
	waiter := newGateWait()
	m, err := NewManager(ManagerConfig{
		Client:          newTestClient(t, srv.URL, nil),
		EnrollmentToken: "fresh-enrollment-token-must-be-ignored-0123456789",
		LiveKitURL:      "wss://voice.example.com",
		CredentialStore: store,
		StatusStore:     recorder,
		Wait:            waiter.wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := startManagerRun(ctx, m)
	eventually(t, "registered via stored credentials", func() bool {
		return recorder.lastState() == hoststatus.RegistrationStateRegistered &&
			heartbeatCalls.Load() >= 1 && len(waiter.snapshot()) >= 1
	})

	if got := enrollCalls.Load(); got != 0 {
		t.Fatalf("stored credentials must skip enrollment, register calls = %d", got)
	}
	states := recorder.stateSequence()
	if states[0] != hoststatus.RegistrationStateRegistering {
		t.Fatalf("first state = %q, want registering (verifying existing credentials)", states[0])
	}
	if states[1] != hoststatus.RegistrationStateRegistered {
		t.Fatalf("second state = %q, want registered", states[1])
	}
	if got := m.ServerID(); got != testServerUUID {
		t.Errorf("ServerID() = %q, want %q", got, testServerUUID)
	}
	loaded, ok, err := store.Load(context.Background())
	if err != nil || !ok || loaded.HostToken != testHostToken || !loaded.HostTokenExpiresAt.Equal(expiry) {
		t.Errorf("stored credentials were modified: (%+v, %v, %v)", loaded, ok, err)
	}

	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("Run after cancel = %v, want nil", err)
	}
	if got := enrollCalls.Load(); got != 0 {
		t.Errorf("enroll calls = %d, want 0", got)
	}
}

func TestManagerConfiguredCredentialsTakePrecedence(t *testing.T) {
	var enrollCalls, heartbeatCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/servers/register":
			enrollCalls.Add(1)
			writeJSONPayload(t, w, http.StatusOK, validEnrollPayload())
		case "/v1/servers/" + testServerUUID + "/heartbeat":
			if got := r.Header.Get("Authorization"); got != "Bearer "+testHostToken {
				t.Errorf("heartbeat Authorization = %q, want configured HostBearer", got)
			}
			heartbeatCalls.Add(1)
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	store := NewMemoryCredentialStore()
	if err := store.Save(context.Background(), Credentials{ServerID: testServerUUID, HostToken: "stored-token-must-not-be-used-0123456789"}); err != nil {
		t.Fatalf("store.Save: %v", err)
	}
	recorder := &statusRecorder{}
	waiter := newGateWait()
	m, err := NewManager(ManagerConfig{
		Client:          newTestClient(t, srv.URL, nil),
		ServerID:        testServerUUID,
		HostToken:       testHostToken,
		EnrollmentToken: testEnrollToken,
		LiveKitURL:      "wss://voice.example.com",
		CredentialStore: store,
		StatusStore:     recorder,
		Wait:            waiter.wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := startManagerRun(ctx, m)
	eventually(t, "heartbeat accepted with configured credentials", func() bool {
		return recorder.lastState() == hoststatus.RegistrationStateRegistered &&
			heartbeatCalls.Load() >= 1 && len(waiter.snapshot()) >= 1
	})
	if enrollCalls.Load() != 0 {
		t.Errorf("configured credentials must skip enrollment, register calls = %d", enrollCalls.Load())
	}
	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("Run after cancel = %v, want nil", err)
	}
}

func TestManagerHeartbeatIntervalBoundsAndFallback(t *testing.T) {
	t.Run("server nextHeartbeatSeconds overrides and is clamped", func(t *testing.T) {
		var heartbeatCalls atomic.Int32
		nextByCall := []int{1, 999, 0, 45}
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/v1/servers/"+testServerUUID+"/heartbeat" {
				t.Errorf("unexpected path %s", r.URL.Path)
				w.WriteHeader(http.StatusNotFound)
				return
			}
			n := int(heartbeatCalls.Add(1))
			next := 45
			if n <= len(nextByCall) {
				next = nextByCall[n-1]
			}
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(next))
		}))
		defer srv.Close()

		recorder := &statusRecorder{}
		waiter := &waitRecorder{}
		m, err := NewManager(ManagerConfig{
			Client:            newTestClient(t, srv.URL, nil),
			ServerID:          testServerUUID,
			HostToken:         testHostToken,
			HeartbeatInterval: 20 * time.Second,
			StatusStore:       recorder,
			Wait:              waiter.wait,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		done := startManagerRun(ctx, m)
		eventually(t, "four heartbeat waits", func() bool { return len(waiter.snapshot()) >= 4 })
		cancel()
		if err := waitForRun(t, done); err != nil {
			t.Fatalf("Run after cancel = %v, want nil", err)
		}
		waits := waiter.snapshot()
		// 1s -> clamped to 5s; 999s -> clamped to 300s; 0 -> keep 300s; 45s -> 45s.
		want := []time.Duration{MinHeartbeatInterval, MaxHeartbeatInterval, MaxHeartbeatInterval, 45 * time.Second}
		for i, expected := range want {
			if waits[i] != expected {
				t.Errorf("wait[%d] = %v, want %v", i, waits[i], expected)
			}
		}
		if recorder.lastState() != hoststatus.RegistrationStateRegistered {
			t.Errorf("last state = %q, want registered", recorder.lastState())
		}
	})

	tests := []struct {
		name       string
		configured time.Duration
		want       time.Duration
	}{
		{name: "zero keeps fallback configured interval", configured: 20 * time.Second, want: 20 * time.Second},
		{name: "below minimum clamped", configured: 1 * time.Second, want: MinHeartbeatInterval},
		{name: "above maximum clamped", configured: time.Hour, want: MaxHeartbeatInterval},
		{name: "zero config uses default 30s", configured: 0, want: DefaultHeartbeatInterval},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var heartbeatCalls atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/v1/servers/"+testServerUUID+"/heartbeat" {
					w.WriteHeader(http.StatusNotFound)
					return
				}
				heartbeatCalls.Add(1)
				writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(0))
			}))
			defer srv.Close()
			waiter := &waitRecorder{}
			m, err := NewManager(ManagerConfig{
				Client:            newTestClient(t, srv.URL, nil),
				ServerID:          testServerUUID,
				HostToken:         testHostToken,
				HeartbeatInterval: tc.configured,
				Wait:              waiter.wait,
			})
			if err != nil {
				t.Fatalf("NewManager: %v", err)
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			done := startManagerRun(ctx, m)
			eventually(t, "two heartbeat waits", func() bool {
				waits := waiter.snapshot()
				return len(waits) >= 2 && heartbeatCalls.Load() >= 2
			})
			cancel()
			if err := waitForRun(t, done); err != nil {
				t.Fatalf("Run after cancel = %v, want nil", err)
			}
			waits := waiter.snapshot()
			for i := 0; i < 2; i++ {
				if waits[i] != tc.want {
					t.Errorf("wait[%d] = %v, want %v", i, waits[i], tc.want)
				}
			}
		})
	}
}

func TestManagerEnrollPermanentFailuresStopWithoutRetry(t *testing.T) {
	tests := []struct {
		name    string
		status  int
		code    string
		message string
	}{
		{name: "unauthorized", status: 401, code: "unauthorized", message: "Invalid enrollment token"},
		{name: "expired", status: 401, code: "expired", message: "Enrollment token has expired"},
		{name: "conflict consumed token", status: 409, code: "conflict", message: "Enrollment token has already been used"},
		{name: "forbidden", status: 403, code: "forbidden", message: "Server is not active"},
		{name: "validation error", status: 400, code: "validation_error", message: "Request validation failed"},
		{name: "unsupported version", status: 426, code: "unsupported_version", message: "Protocol version is not supported"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var enrollCalls atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				enrollCalls.Add(1)
				// Echo the token to prove client, manager and status scrub it.
				writeAPIErrorResponse(t, w, tc.status, tc.code, tc.message+" token="+testEnrollToken)
			}))
			defer srv.Close()

			recorder := &statusRecorder{}
			waiter := &waitRecorder{}
			m, err := NewManager(ManagerConfig{
				Client:          newTestClient(t, srv.URL, nil),
				EnrollmentToken: testEnrollToken,
				LiveKitURL:      "wss://voice.example.com",
				StatusStore:     recorder,
				Wait:            waiter.wait,
			})
			if err != nil {
				t.Fatalf("NewManager: %v", err)
			}
			runErr := waitForRun(t, startManagerRun(context.Background(), m))
			if runErr == nil {
				t.Fatal("Run must return an error for a permanent enrollment failure")
			}
			if got := enrollCalls.Load(); got != 1 {
				t.Errorf("enroll calls = %d, want exactly 1 (no retry)", got)
			}
			if waits := waiter.snapshot(); len(waits) != 0 {
				t.Errorf("waits = %v, want none", waits)
			}
			states := recorder.stateSequence()
			if len(states) != 2 || states[0] != hoststatus.RegistrationStateRegistering || states[1] != hoststatus.RegistrationStateFailed {
				t.Fatalf("states = %v, want [registering failed]", states)
			}
			// The control plane may return a successful enrollment token only to
			// fail; a failed status must never claim registration.
			for _, status := range recorder.snapshot() {
				if status.Registered {
					t.Fatalf("status %+v must not be registered", status)
				}
			}
			last, _ := recorder.last()
			if last.State != hoststatus.RegistrationStateFailed || last.Registered || last.ServerID != "" {
				t.Errorf("last status = %+v, want failed without serverId", last)
			}
			if !strings.Contains(last.Reason, tc.code) || !strings.Contains(last.Reason, "enrollment failed") {
				t.Errorf("reason = %q, want enrollment failure with code %q", last.Reason, tc.code)
			}
			if len(last.Reason) > maxReasonLength || strings.ContainsAny(last.Reason, "\r\n\t") {
				t.Errorf("reason is not sanitized: %q", last.Reason)
			}
			if strings.Contains(last.Reason, testEnrollToken) {
				t.Fatalf("status reason leaked enrollment token: %q", last.Reason)
			}
			if !strings.Contains(last.Reason, "[REDACTED]") {
				t.Errorf("status reason should mark redacted token: %q", last.Reason)
			}
			if strings.Contains(runErr.Error(), testEnrollToken) {
				t.Fatalf("returned error leaked enrollment token: %v", runErr)
			}
			var apiErr *APIError
			if !errors.As(runErr, &apiErr) || apiErr.Status != tc.status {
				t.Fatalf("Run error = %v (%T), want wrapped *APIError with status %d", runErr, runErr, tc.status)
			}
			if got := m.Status(); got.State != hoststatus.RegistrationStateFailed || got.Registered {
				t.Errorf("Status() = %+v, want failed", got)
			}
		})
	}
}

func TestManagerEnrollRetryableFailureIsBounded(t *testing.T) {
	var enrollCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		enrollCalls.Add(1)
		writeAPIErrorResponse(t, w, http.StatusServiceUnavailable, "service_unavailable", "Service temporarily unavailable")
	}))
	defer srv.Close()

	recorder := &statusRecorder{}
	waiter := &waitRecorder{}
	m, err := NewManager(ManagerConfig{
		Client:            newTestClient(t, srv.URL, nil),
		EnrollmentToken:   testEnrollToken,
		LiveKitURL:        "wss://voice.example.com",
		MaxEnrollAttempts: 3,
		StatusStore:       recorder,
		Wait:              waiter.wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	runErr := waitForRun(t, startManagerRun(context.Background(), m))
	if runErr == nil {
		t.Fatal("Run must fail after exhausting enrollment attempts")
	}
	if got := enrollCalls.Load(); got != 3 {
		t.Fatalf("enroll calls = %d, want 3", got)
	}
	waits := waiter.snapshot()
	if len(waits) != 2 {
		t.Fatalf("waits = %v, want 2 backoff waits", waits)
	}
	if !inRange(waits[0], 500*time.Millisecond, 1*time.Second) {
		t.Errorf("first backoff = %v, want [500ms, 1s]", waits[0])
	}
	if !inRange(waits[1], 1*time.Second, 2*time.Second) {
		t.Errorf("second backoff = %v, want [1s, 2s]", waits[1])
	}
	last, _ := recorder.last()
	if last.State != hoststatus.RegistrationStateFailed || last.Registered {
		t.Errorf("last status = %+v, want failed", last)
	}
	if !strings.Contains(last.Reason, "service_unavailable") {
		t.Errorf("reason = %q, want service_unavailable", last.Reason)
	}
	if strings.Contains(last.Reason, testEnrollToken) || strings.Contains(runErr.Error(), testEnrollToken) {
		t.Fatal("enrollment token leaked into failure output")
	}
}

func TestManagerEnrollRetriesTransientFailureThenSucceeds(t *testing.T) {
	var enrollCalls, heartbeatCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/servers/register":
			if enrollCalls.Add(1) < 3 {
				writeAPIErrorResponse(t, w, http.StatusServiceUnavailable, "service_unavailable", "Service temporarily unavailable")
				return
			}
			writeJSONPayload(t, w, http.StatusOK, validEnrollPayload())
		case "/v1/servers/" + testServerUUID + "/heartbeat":
			heartbeatCalls.Add(1)
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	recorder := &statusRecorder{}
	waiter := &waitRecorder{}
	m, err := NewManager(ManagerConfig{
		Client:            newTestClient(t, srv.URL, nil),
		EnrollmentToken:   testEnrollToken,
		LiveKitURL:        "wss://voice.example.com",
		MaxEnrollAttempts: 3,
		StatusStore:       recorder,
		Wait:              waiter.wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := startManagerRun(ctx, m)
	eventually(t, "enrollment recovery and heartbeat", func() bool {
		return recorder.lastState() == hoststatus.RegistrationStateRegistered &&
			enrollCalls.Load() == 3 && heartbeatCalls.Load() >= 1 && len(waiter.snapshot()) >= 3
	})
	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("Run after cancel = %v, want nil", err)
	}
	waits := waiter.snapshot()
	if !inRange(waits[0], 500*time.Millisecond, 1*time.Second) {
		t.Errorf("first enroll backoff = %v, want [500ms, 1s]", waits[0])
	}
	if !inRange(waits[1], 1*time.Second, 2*time.Second) {
		t.Errorf("second enroll backoff = %v, want [1s, 2s]", waits[1])
	}
	if waits[2] != 30*time.Second {
		t.Errorf("heartbeat wait = %v, want 30s", waits[2])
	}
	if states := recorder.stateSequence(); states[0] != hoststatus.RegistrationStateRegistering {
		t.Errorf("first state = %q, want registering", states[0])
	}
}

func TestManagerEnrollMissingLiveKitURL(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	recorder := &statusRecorder{}
	m, err := NewManager(ManagerConfig{
		Client:          newTestClient(t, srv.URL, nil),
		EnrollmentToken: testEnrollToken,
		StatusStore:     recorder,
		Wait:            (&waitRecorder{}).wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	runErr := waitForRun(t, startManagerRun(context.Background(), m))
	if !errors.Is(runErr, ErrInvalidArgument) {
		t.Fatalf("Run error = %v, want ErrInvalidArgument", runErr)
	}
	if got := calls.Load(); got != 0 {
		t.Fatalf("missing livekitUrl triggered %d HTTP requests, want 0", got)
	}
	last, _ := recorder.last()
	if last.State != hoststatus.RegistrationStateFailed || !strings.Contains(last.Reason, "livekitUrl") {
		t.Fatalf("last status = %+v, want failed with livekitUrl reason", last)
	}
}

func TestManagerHeartbeatTransientFailureRecovers(t *testing.T) {
	echoHostToken := func(code, message string) func(w http.ResponseWriter, r *http.Request) {
		return func(w http.ResponseWriter, r *http.Request) {
			writeAPIErrorResponse(t, w, http.StatusServiceUnavailable, code, message+" token="+testHostToken)
		}
	}
	tests := []struct {
		name     string
		fail     func(w http.ResponseWriter, r *http.Request)
		wantWait func(time.Duration) bool
		wantWord string
	}{
		{
			name:     "503 service unavailable with echoed token",
			fail:     echoHostToken("service_unavailable", "upstream down"),
			wantWait: func(d time.Duration) bool { return inRange(d, 500*time.Millisecond, 1*time.Second) },
			wantWord: "service_unavailable",
		},
		{
			name: "500 html body",
			fail: func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(http.StatusInternalServerError)
				_, _ = io.WriteString(w, "<html>"+testHostToken+"</html>")
			},
			wantWait: func(d time.Duration) bool { return inRange(d, 500*time.Millisecond, 1*time.Second) },
			wantWord: "500",
		},
		{
			name: "malformed 200 body",
			fail: func(w http.ResponseWriter, r *http.Request) {
				writeRawJSON(w, http.StatusOK, "{not json")
			},
			wantWait: func(d time.Duration) bool { return inRange(d, 500*time.Millisecond, 1*time.Second) },
			wantWord: "invalid",
		},
		{
			name: "200 with non-online status",
			fail: func(w http.ResponseWriter, r *http.Request) {
				writeJSONPayload(t, w, http.StatusOK, map[string]any{
					"serverId":             testServerUUID,
					"status":               "offline",
					"nextHeartbeatSeconds": 30,
					"serverTime":           "2026-12-25T08:05:00Z",
				})
			},
			wantWait: func(d time.Duration) bool { return inRange(d, 500*time.Millisecond, 1*time.Second) },
			wantWord: "invalid",
		},
		{
			name: "429 rate limited honors Retry-After",
			fail: func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Retry-After", "7")
				writeAPIErrorResponse(t, w, http.StatusTooManyRequests, "rate_limited", "Too many requests")
			},
			wantWait: func(d time.Duration) bool { return d == 7*time.Second },
			wantWord: "rate_limited",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var heartbeatCalls atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/v1/servers/"+testServerUUID+"/heartbeat" {
					t.Errorf("unexpected path %s", r.URL.Path)
					w.WriteHeader(http.StatusNotFound)
					return
				}
				if heartbeatCalls.Add(1) == 1 {
					tc.fail(w, r)
					return
				}
				writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
			}))
			defer srv.Close()

			recorder := &statusRecorder{}
			waiter := &waitRecorder{}
			m, err := NewManager(ManagerConfig{
				Client:            newTestClient(t, srv.URL, nil),
				ServerID:          testServerUUID,
				HostToken:         testHostToken,
				HeartbeatInterval: 20 * time.Second,
				StatusStore:       recorder,
				Wait:              waiter.wait,
			})
			if err != nil {
				t.Fatalf("NewManager: %v", err)
			}
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			done := startManagerRun(ctx, m)
			eventually(t, "failed then registered after heartbeat recovery", func() bool {
				return recorder.lastState() == hoststatus.RegistrationStateRegistered &&
					heartbeatCalls.Load() >= 2 && len(waiter.snapshot()) >= 2
			})
			cancel()
			if err := waitForRun(t, done); err != nil {
				t.Fatalf("Run after cancel = %v, want nil", err)
			}

			states := recorder.stateSequence()
			if len(states) < 3 || states[0] != hoststatus.RegistrationStateRegistering || states[1] != hoststatus.RegistrationStateFailed {
				t.Fatalf("states = %v, want registering -> failed -> registered", states)
			}
			// No "registered" may appear before the failure.
			for i := 0; i < 2; i++ {
				if states[i] == hoststatus.RegistrationStateRegistered {
					t.Fatalf("states = %v reported registered before recovering", states)
				}
			}
			failedStatus := recorder.snapshot()[1]
			if failedStatus.Registered || failedStatus.ServerID != "" {
				t.Errorf("failed status = %+v, must not claim registration", failedStatus)
			}
			if !strings.Contains(failedStatus.Reason, "heartbeat failed") || !strings.Contains(failedStatus.Reason, tc.wantWord) {
				t.Errorf("failed reason = %q, want heartbeat failure mentioning %q", failedStatus.Reason, tc.wantWord)
			}
			if strings.Contains(failedStatus.Reason, testHostToken) {
				t.Fatalf("failed reason leaked host token: %q", failedStatus.Reason)
			}
			if len(failedStatus.Reason) > maxReasonLength || strings.ContainsAny(failedStatus.Reason, "\r\n\t") {
				t.Errorf("failed reason not sanitized: %q", failedStatus.Reason)
			}
			current := m.Status()
			if current.State != hoststatus.RegistrationStateRegistered || !current.Registered || current.ServerID != testServerUUID || current.Reason != "" {
				t.Errorf("recovered status = %+v, want registered without reason", current)
			}
			waits := waiter.snapshot()
			if !tc.wantWait(waits[0]) {
				t.Errorf("backoff wait = %v, does not match expectation", waits[0])
			}
			if waits[1] != 30*time.Second {
				t.Errorf("post-recovery wait = %v, want 30s", waits[1])
			}
		})
	}
}

func TestManagerHeartbeatCredentialRejectedStops(t *testing.T) {
	tests := []struct {
		name     string
		status   int
		code     string
		message  string
		envelope bool
	}{
		{name: "expired host token", status: 401, code: "expired", message: "Host token has expired", envelope: true},
		{name: "invalid host token", status: 401, code: "unauthorized", message: "Invalid host token", envelope: true},
		{name: "suspended server", status: 403, code: "forbidden", message: "Server is suspended", envelope: true},
		{name: "server not found", status: 404, code: "not_found", message: "Server not found", envelope: true},
		{name: "gone without envelope", status: 410, envelope: false},
		{name: "conflict", status: 409, code: "conflict", message: "Server state conflict", envelope: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			var heartbeatCalls atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				heartbeatCalls.Add(1)
				if tc.envelope {
					// Echo the host token to verify scrubbing.
					writeAPIErrorResponse(t, w, tc.status, tc.code, tc.message+" token="+testHostToken)
					return
				}
				w.WriteHeader(tc.status)
			}))
			defer srv.Close()

			recorder := &statusRecorder{}
			waiter := &waitRecorder{}
			m, err := NewManager(ManagerConfig{
				Client:      newTestClient(t, srv.URL, nil),
				ServerID:    testServerUUID,
				HostToken:   testHostToken,
				StatusStore: recorder,
				Wait:        waiter.wait,
			})
			if err != nil {
				t.Fatalf("NewManager: %v", err)
			}
			runErr := waitForRun(t, startManagerRun(context.Background(), m))
			if runErr == nil {
				t.Fatal("Run must stop with an error when the host credential is rejected")
			}
			if got := heartbeatCalls.Load(); got != 1 {
				t.Errorf("heartbeat calls = %d, want exactly 1 (no retry after rejection)", got)
			}
			if waits := waiter.snapshot(); len(waits) != 0 {
				t.Errorf("waits = %v, want none", waits)
			}
			states := recorder.stateSequence()
			if len(states) != 2 || states[0] != hoststatus.RegistrationStateRegistering || states[1] != hoststatus.RegistrationStateFailed {
				t.Fatalf("states = %v, want [registering failed]", states)
			}
			last, _ := recorder.last()
			if last.State != hoststatus.RegistrationStateFailed || last.Registered || last.ServerID != "" {
				t.Errorf("last status = %+v, want failed without serverId", last)
			}
			if !strings.Contains(last.Reason, strconv.Itoa(tc.status)) {
				t.Errorf("reason = %q, want HTTP status %d", last.Reason, tc.status)
			}
			if strings.Contains(last.Reason, testHostToken) {
				t.Fatalf("status reason leaked host token: %q", last.Reason)
			}
			if strings.Contains(runErr.Error(), testHostToken) {
				t.Fatalf("returned error leaked host token: %v", runErr)
			}
			var apiErr *APIError
			if !errors.As(runErr, &apiErr) || apiErr.Status != tc.status {
				t.Fatalf("Run error = %v (%T), want wrapped *APIError status %d", runErr, runErr, tc.status)
			}
			if got := m.Status(); got.Registered {
				t.Errorf("Status() = %+v, must not be registered", got)
			}
		})
	}
}

func TestManagerLogsDoNotContainTokens(t *testing.T) {
	newLogger := func() (*slog.Logger, *lockedBuffer) {
		buf := &lockedBuffer{}
		return slog.New(slog.NewTextHandler(buf, &slog.HandlerOptions{Level: slog.LevelDebug})), buf
	}

	t.Run("enrollment failure", func(t *testing.T) {
		logger, buf := newLogger()
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			writeAPIErrorResponse(t, w, http.StatusUnauthorized, "unauthorized", "rejected "+testEnrollToken)
		}))
		defer srv.Close()
		recorder := &statusRecorder{}
		m, err := NewManager(ManagerConfig{
			Client:          newTestClient(t, srv.URL, func(o *ClientOptions) { o.Logger = logger }),
			EnrollmentToken: testEnrollToken,
			LiveKitURL:      "wss://voice.example.com",
			StatusStore:     recorder,
			Wait:            (&waitRecorder{}).wait,
			Logger:          logger,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		runErr := waitForRun(t, startManagerRun(context.Background(), m))
		if runErr == nil {
			t.Fatal("expected enrollment failure")
		}
		logged := buf.String()
		if !strings.Contains(logged, "host enrollment failed") {
			t.Errorf("logs missing enrollment failure record: %s", logged)
		}
		if !strings.Contains(logged, "op=enroll") {
			t.Errorf("logs missing client debug record: %s", logged)
		}
		last, _ := recorder.last()
		for _, secret := range []string{testEnrollToken, testHostToken, "Bearer "} {
			if strings.Contains(logged, secret) {
				t.Fatalf("logs leaked %q: %s", secret, logged)
			}
			if strings.Contains(runErr.Error(), secret) {
				t.Fatalf("returned error leaked %q: %v", secret, runErr)
			}
			if strings.Contains(last.Reason, secret) {
				t.Fatalf("status reason leaked %q: %q", secret, last.Reason)
			}
		}
	})

	t.Run("heartbeat transient then rejected", func(t *testing.T) {
		logger, buf := newLogger()
		var heartbeatCalls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case enrollPath:
				writeJSONPayload(t, w, http.StatusOK, validEnrollPayload())
			case "/v1/servers/" + testServerUUID + "/heartbeat":
				if heartbeatCalls.Add(1) == 1 {
					writeRawJSON(w, http.StatusServiceUnavailable,
						`{"error":{"code":"service_unavailable","message":"down for token `+testHostToken+`","requestId":"`+testRequestID+`"}}`)
					return
				}
				writeAPIErrorResponse(t, w, http.StatusUnauthorized, "expired", "Host token has expired: "+testHostToken)
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer srv.Close()
		recorder := &statusRecorder{}
		m, err := NewManager(ManagerConfig{
			Client:          newTestClient(t, srv.URL, func(o *ClientOptions) { o.Logger = logger }),
			EnrollmentToken: testEnrollToken,
			LiveKitURL:      "wss://voice.example.com",
			StatusStore:     recorder,
			Wait:            (&waitRecorder{}).wait,
			Logger:          logger,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		runErr := waitForRun(t, startManagerRun(context.Background(), m))
		if runErr == nil {
			t.Fatal("expected heartbeat credential rejection")
		}
		logged := buf.String()
		for _, want := range []string{"host enrolled", "host heartbeat failed", "rejected"} {
			if !strings.Contains(logged, want) {
				t.Errorf("logs missing %q: %s", want, logged)
			}
		}
		if !strings.Contains(logged, "[REDACTED]") {
			t.Errorf("logs should show a redacted token marker: %s", logged)
		}
		last, _ := recorder.last()
		for _, secret := range []string{testEnrollToken, testHostToken, "Bearer "} {
			if strings.Contains(logged, secret) {
				t.Fatalf("logs leaked %q: %s", secret, logged)
			}
			if strings.Contains(runErr.Error(), secret) {
				t.Fatalf("returned error leaked %q: %v", secret, runErr)
			}
			if strings.Contains(last.Reason, secret) {
				t.Fatalf("status reason leaked %q: %q", secret, last.Reason)
			}
		}
		if m.Status().Registered {
			t.Errorf("Status() = %+v, must not be registered after rejection", m.Status())
		}
		states := recorder.stateSequence()
		if len(states) == 0 || states[len(states)-1] != hoststatus.RegistrationStateFailed {
			t.Errorf("final state sequence = %v, want last state failed", states)
		}
	})
}

func TestManagerHealthSourceDefaultsAndCounters(t *testing.T) {
	t.Run("nil health source reports unhealthy without usage counters", func(t *testing.T) {
		heartbeatRequests := make(chan capturedRequest, 4)
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			heartbeatRequests <- captureRequest(r)
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
		}))
		defer srv.Close()
		recorder := &statusRecorder{}
		waiter := newGateWait()
		m, err := NewManager(ManagerConfig{
			Client:      newTestClient(t, srv.URL, nil),
			ServerID:    testServerUUID,
			HostToken:   testHostToken,
			StatusStore: recorder,
			Wait:        waiter.wait,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		done := startManagerRun(ctx, m)
		req := nextCaptured(t, heartbeatRequests)
		body := decodeJSONMap(t, req.Body)
		if len(body) != 2 {
			t.Fatalf("heartbeat body = %s, want livekitHealthy and serverTime only", string(req.Body))
		}
		if got := string(body["livekitHealthy"]); got != "false" {
			t.Errorf("livekitHealthy = %s, want false when health source is nil", got)
		}
		_, hasServerTime := body["serverTime"]
		if !hasServerTime {
			t.Error("heartbeat body missing serverTime")
		}
		if _, ok := body["onlineUsers"]; ok {
			t.Error("onlineUsers must be omitted without a health source")
		}
		if _, ok := body["activeRooms"]; ok {
			t.Error("activeRooms must be omitted without a health source")
		}
		cancel()
		if err := waitForRun(t, done); err != nil {
			t.Fatalf("Run after cancel = %v, want nil", err)
		}
	})

	t.Run("negative counters are omitted and zero is kept", func(t *testing.T) {
		heartbeatRequests := make(chan capturedRequest, 4)
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			heartbeatRequests <- captureRequest(r)
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
		}))
		defer srv.Close()
		waiter := newGateWait()
		m, err := NewManager(ManagerConfig{
			Client:    newTestClient(t, srv.URL, nil),
			ServerID:  testServerUUID,
			HostToken: testHostToken,
			HealthSource: HealthSourceFunc(func(context.Context) HealthSnapshot {
				return HealthSnapshot{LivekitHealthy: true, OnlineUsers: intPtr(-3), ActiveRooms: intPtr(0)}
			}),
			Wait: waiter.wait,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		done := startManagerRun(ctx, m)
		req := nextCaptured(t, heartbeatRequests)
		body := decodeJSONMap(t, req.Body)
		if got := string(body["livekitHealthy"]); got != "true" {
			t.Errorf("livekitHealthy = %s, want true", got)
		}
		if _, ok := body["onlineUsers"]; ok {
			t.Errorf("negative onlineUsers must be omitted: %s", string(req.Body))
		}
		if got := string(body["activeRooms"]); got != "0" {
			t.Errorf("activeRooms = %s, want 0", got)
		}
		if len(body) != 3 {
			t.Errorf("body keys = %d (%s), want livekitHealthy, serverTime, activeRooms", len(body), string(req.Body))
		}
		cancel()
		if err := waitForRun(t, done); err != nil {
			t.Fatalf("Run after cancel = %v, want nil", err)
		}
	})
}

func TestManagerHeartbeatsDoNotOverlap(t *testing.T) {
	var current, maxConcurrent, heartbeatCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		now := current.Add(1)
		for {
			previous := maxConcurrent.Load()
			if now <= previous || maxConcurrent.CompareAndSwap(previous, now) {
				break
			}
		}
		defer current.Add(-1)
		heartbeatCalls.Add(1)
		time.Sleep(10 * time.Millisecond)
		writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
	}))
	defer srv.Close()

	recorder := &statusRecorder{}
	waiter := &waitRecorder{} // returns immediately, so only loop structure prevents overlap
	m, err := NewManager(ManagerConfig{
		Client:      newTestClient(t, srv.URL, nil),
		ServerID:    testServerUUID,
		HostToken:   testHostToken,
		StatusStore: recorder,
		Wait:        waiter.wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := startManagerRun(ctx, m)
	eventually(t, "at least five sequential heartbeats", func() bool {
		return heartbeatCalls.Load() >= 5 && recorder.lastState() == hoststatus.RegistrationStateRegistered
	})
	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("Run after cancel = %v, want nil", err)
	}
	if got := maxConcurrent.Load(); got != 1 {
		t.Fatalf("max concurrent heartbeats = %d, want 1", got)
	}
	eventually(t, "in-flight heartbeat handler to finish", func() bool { return current.Load() == 0 })
}

func TestManagerRejectsConcurrentRunAndCanRestart(t *testing.T) {
	var heartbeatCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/servers/"+testServerUUID+"/heartbeat" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		heartbeatCalls.Add(1)
		writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
	}))
	defer srv.Close()
	recorder := &statusRecorder{}
	waiter := newGateWait()
	m, err := NewManager(ManagerConfig{
		Client:      newTestClient(t, srv.URL, nil),
		ServerID:    testServerUUID,
		HostToken:   testHostToken,
		StatusStore: recorder,
		Wait:        waiter.wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	done := startManagerRun(ctx, m)
	eventually(t, "first run waiting between heartbeats", func() bool {
		return len(waiter.snapshot()) >= 1 && recorder.lastState() == hoststatus.RegistrationStateRegistered
	})
	if err := m.Run(ctx); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatalf("second concurrent Run = %v, want ErrAlreadyRunning", err)
	}
	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("first Run after cancel = %v, want nil", err)
	}
	firstRunBeats := heartbeatCalls.Load()

	// A finished Manager may be run again (used by supervisors that restart it).
	ctx2, cancel2 := context.WithCancel(context.Background())
	done2 := startManagerRun(ctx2, m)
	eventually(t, "second run heartbeat", func() bool { return heartbeatCalls.Load() > firstRunBeats })
	cancel2()
	if err := waitForRun(t, done2); err != nil {
		t.Fatalf("second Run after cancel = %v, want nil", err)
	}
}

func TestManagerContextCancellation(t *testing.T) {
	t.Run("already cancelled context performs no work", func(t *testing.T) {
		var calls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls.Add(1)
			w.WriteHeader(http.StatusInternalServerError)
		}))
		defer srv.Close()
		recorder := &statusRecorder{}
		m, err := NewManager(ManagerConfig{
			Client:          newTestClient(t, srv.URL, nil),
			EnrollmentToken: testEnrollToken,
			LiveKitURL:      "wss://voice.example.com",
			StatusStore:     recorder,
			Wait:            (&waitRecorder{}).wait,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		if err := m.Run(ctx); err != nil {
			t.Fatalf("Run with cancelled ctx = %v, want nil", err)
		}
		if calls.Load() != 0 {
			t.Errorf("cancelled Run sent %d requests, want 0", calls.Load())
		}
		if len(recorder.snapshot()) != 0 {
			t.Errorf("cancelled Run published status %v, want none", recorder.stateSequence())
		}
		if got := m.Status(); got.State != hoststatus.RegistrationStateUnconfigured {
			t.Errorf("Status() = %+v, want unconfigured", got)
		}
	})

	t.Run("cancel during enrollment backoff wait exits promptly", func(t *testing.T) {
		var enrollCalls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			enrollCalls.Add(1)
			writeAPIErrorResponse(t, w, http.StatusServiceUnavailable, "service_unavailable", "unavailable")
		}))
		defer srv.Close()
		entered := make(chan time.Duration, 4)
		blockingWait := func(ctx context.Context, d time.Duration) error {
			entered <- d
			<-ctx.Done()
			return ctx.Err()
		}
		recorder := &statusRecorder{}
		m, err := NewManager(ManagerConfig{
			Client:            newTestClient(t, srv.URL, nil),
			EnrollmentToken:   testEnrollToken,
			LiveKitURL:        "wss://voice.example.com",
			MaxEnrollAttempts: 3,
			StatusStore:       recorder,
			Wait:              blockingWait,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		done := startManagerRun(ctx, m)
		select {
		case <-entered:
		case <-time.After(3 * time.Second):
			t.Fatal("manager never entered the enrollment backoff wait")
		}
		cancel()
		if err := waitForRun(t, done); err != nil {
			t.Fatalf("Run after cancel = %v, want nil", err)
		}
		if got := enrollCalls.Load(); got != 1 {
			t.Errorf("enroll calls = %d, want 1 (no retry after cancellation)", got)
		}
		if last, _ := recorder.last(); last.State != hoststatus.RegistrationStateRegistering {
			t.Errorf("last state after cancellation = %+v, want registering (not failed)", last)
		}
	})

	t.Run("cancel during in-flight heartbeat exits promptly", func(t *testing.T) {
		started := make(chan struct{}, 1)
		finished := make(chan struct{}, 1)
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			// Consume the body so net/http performs a background read and notices
			// when the client cancels and closes the connection.
			_, _ = io.Copy(io.Discard, r.Body)
			select {
			case started <- struct{}{}:
			default:
			}
			<-r.Context().Done()
			finished <- struct{}{}
		}))
		defer srv.Close()
		recorder := &statusRecorder{}
		m, err := NewManager(ManagerConfig{
			Client:      newTestClient(t, srv.URL, nil),
			ServerID:    testServerUUID,
			HostToken:   testHostToken,
			StatusStore: recorder,
			Wait:        (&waitRecorder{}).wait,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		done := startManagerRun(ctx, m)
		select {
		case <-started:
		case <-time.After(3 * time.Second):
			t.Fatal("heartbeat request never reached the test server")
		}
		cancel()
		if err := waitForRun(t, done); err != nil {
			t.Fatalf("Run after cancel = %v, want nil", err)
		}
		select {
		case <-finished:
		case <-time.After(3 * time.Second):
			t.Fatal("in-flight heartbeat request was not cancelled")
		}
		if last, _ := recorder.last(); last.State == hoststatus.RegistrationStateRegistered || last.Registered {
			t.Errorf("in-flight cancelled heartbeat must not report registered: %+v", last)
		}
	})

	t.Run("cancel while waiting between heartbeats", func(t *testing.T) {
		var heartbeatCalls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			heartbeatCalls.Add(1)
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
		}))
		defer srv.Close()
		waiter := newGateWait()
		m, err := NewManager(ManagerConfig{
			Client:    newTestClient(t, srv.URL, nil),
			ServerID:  testServerUUID,
			HostToken: testHostToken,
			Wait:      waiter.wait,
		})
		if err != nil {
			t.Fatalf("NewManager: %v", err)
		}
		ctx, cancel := context.WithCancel(context.Background())
		done := startManagerRun(ctx, m)
		eventually(t, "manager waiting between heartbeats", func() bool { return len(waiter.snapshot()) >= 1 })
		before := heartbeatCalls.Load()
		cancel()
		if err := waitForRun(t, done); err != nil {
			t.Fatalf("Run after cancel = %v, want nil", err)
		}
		if got := heartbeatCalls.Load(); got != before {
			t.Errorf("heartbeat calls after cancel = %d, want %d", got, before)
		}
	})
}

type failingCredentialStore struct {
	loadErr   error
	saveErr   error
	saveCalls atomic.Int32
}

func (s *failingCredentialStore) Load(context.Context) (Credentials, bool, error) {
	if s.loadErr != nil {
		return Credentials{}, false, s.loadErr
	}
	return Credentials{}, false, nil
}

func (s *failingCredentialStore) Save(context.Context, Credentials) error {
	s.saveCalls.Add(1)
	return s.saveErr
}

func TestManagerCredentialStoreLoadFailure(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	recorder := &statusRecorder{}
	m, err := NewManager(ManagerConfig{
		Client:          newTestClient(t, srv.URL, nil),
		EnrollmentToken: testEnrollToken,
		LiveKitURL:      "wss://voice.example.com",
		CredentialStore: &failingCredentialStore{loadErr: errors.New("credential vault is locked")},
		StatusStore:     recorder,
		Wait:            (&waitRecorder{}).wait,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	runErr := waitForRun(t, startManagerRun(context.Background(), m))
	if runErr == nil {
		t.Fatal("Run must fail when the credential store cannot be read")
	}
	if !strings.Contains(runErr.Error(), "credential vault is locked") {
		t.Errorf("Run error = %v, want store failure", runErr)
	}
	if calls.Load() != 0 {
		t.Errorf("store load failure triggered %d HTTP requests, want 0", calls.Load())
	}
	last, _ := recorder.last()
	if last.State != hoststatus.RegistrationStateFailed || last.Registered || !strings.Contains(last.Reason, "host registration could not start") {
		t.Errorf("last status = %+v, want failed with startup reason", last)
	}
}

func TestManagerSaveFailureStillHeartbeats(t *testing.T) {
	var heartbeatCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/servers/register":
			writeJSONPayload(t, w, http.StatusOK, validEnrollPayload())
		case "/v1/servers/" + testServerUUID + "/heartbeat":
			heartbeatCalls.Add(1)
			writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()
	buf := &lockedBuffer{}
	logger := slog.New(slog.NewTextHandler(buf, nil))
	store := &failingCredentialStore{saveErr: errors.New("disk full")}
	recorder := &statusRecorder{}
	waiter := newGateWait()
	m, err := NewManager(ManagerConfig{
		Client:          newTestClient(t, srv.URL, nil),
		EnrollmentToken: testEnrollToken,
		LiveKitURL:      "wss://voice.example.com",
		CredentialStore: store,
		StatusStore:     recorder,
		Wait:            waiter.wait,
		Logger:          logger,
	})
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := startManagerRun(ctx, m)
	eventually(t, "registered despite save failure", func() bool {
		return recorder.lastState() == hoststatus.RegistrationStateRegistered &&
			heartbeatCalls.Load() >= 1 && len(waiter.snapshot()) >= 1
	})
	if store.saveCalls.Load() != 1 {
		t.Errorf("save calls = %d, want 1", store.saveCalls.Load())
	}
	logged := buf.String()
	if !strings.Contains(logged, "failed to persist host credentials") {
		t.Errorf("logs missing save failure warning: %s", logged)
	}
	for _, secret := range []string{testEnrollToken, testHostToken, "Bearer "} {
		if strings.Contains(logged, secret) {
			t.Fatalf("logs leaked %q: %s", secret, logged)
		}
	}
	cancel()
	if err := waitForRun(t, done); err != nil {
		t.Fatalf("Run after cancel = %v, want nil", err)
	}
}

func TestMemoryCredentialStore(t *testing.T) {
	ctx := context.Background()
	store := NewMemoryCredentialStore()
	if creds, ok, err := store.Load(ctx); err != nil || ok || creds != (Credentials{}) {
		t.Fatalf("empty Load = (%+v, %v, %v), want zero, false, nil", creds, ok, err)
	}
	if err := store.Save(ctx, Credentials{ServerID: testServerUUID}); err == nil {
		t.Fatal("Save accepted incomplete credentials")
	} else if !errors.Is(err, ErrInvalidArgument) || strings.Contains(err.Error(), testHostToken) {
		t.Fatalf("Save error = %v, want ErrInvalidArgument without secrets", err)
	}

	expiry := time.Date(2026, 12, 25, 9, 0, 0, 0, time.UTC)
	want := Credentials{ServerID: testServerUUID, HostToken: testHostToken, HostTokenExpiresAt: expiry}
	if err := store.Save(ctx, want); err != nil {
		t.Fatalf("Save: %v", err)
	}
	got, ok, err := store.Load(ctx)
	if err != nil || !ok || got != want {
		t.Fatalf("Load = (%+v, %v, %v), want %+v", got, ok, err, want)
	}
	got.HostToken = "mutated-copy"
	if again, _, _ := store.Load(ctx); again.HostToken != testHostToken {
		t.Fatal("Load must return a copy of the stored credentials")
	}

	second := Credentials{ServerID: testServerUUID, HostToken: "host-token-second-0123456789abcdef"}
	if err := store.Save(ctx, second); err != nil {
		t.Fatalf("second Save: %v", err)
	}
	if loaded, _, _ := store.Load(ctx); loaded != second {
		t.Fatalf("Load after overwrite = %+v, want %+v", loaded, second)
	}

	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if _, _, err := store.Load(cancelled); !errors.Is(err, context.Canceled) {
		t.Errorf("Load(cancelled) error = %v, want context.Canceled", err)
	}
	if err := store.Save(cancelled, second); !errors.Is(err, context.Canceled) {
		t.Errorf("Save(cancelled) error = %v, want context.Canceled", err)
	}
}

func TestClampHeartbeatSeconds(t *testing.T) {
	tests := []struct {
		seconds int
		want    time.Duration
	}{
		{seconds: 0, want: 0},
		{seconds: -5, want: 0},
		{seconds: 1, want: MinHeartbeatInterval},
		{seconds: 5, want: 5 * time.Second},
		{seconds: 30, want: 30 * time.Second},
		{seconds: 300, want: MaxHeartbeatInterval},
		{seconds: 301, want: MaxHeartbeatInterval},
		{seconds: int(^uint(0) >> 1), want: MaxHeartbeatInterval},
	}
	for _, tc := range tests {
		if got := clampHeartbeatSeconds(tc.seconds); got != tc.want {
			t.Errorf("clampHeartbeatSeconds(%d) = %v, want %v", tc.seconds, got, tc.want)
		}
	}
}

func TestManagerBackoffDelayBounds(t *testing.T) {
	m := &Manager{rand: zeroReader{}}
	for failures := 1; failures <= 12; failures++ {
		delay := m.backoffDelay(failures, errors.New("transport"))
		base := defaultMinBackoff << (failures - 1)
		if base > defaultMaxBackoff || base <= 0 {
			base = defaultMaxBackoff
		}
		if delay < base/2 || delay > base {
			t.Errorf("failures=%d delay=%v, want within [%v, %v]", failures, delay, base/2, base)
		}
		if delay > defaultMaxBackoff {
			t.Errorf("failures=%d delay=%v exceeds max %v", failures, delay, defaultMaxBackoff)
		}
	}
	if delay := m.backoffDelay(1, &APIError{Status: 429, RetryAfter: 7 * time.Second}); delay != 7*time.Second {
		t.Errorf("Retry-After delay = %v, want 7s", delay)
	}
	if delay := m.backoffDelay(1, &APIError{Status: 429, RetryAfter: time.Hour}); delay != defaultMaxBackoff {
		t.Errorf("Retry-After delay = %v, want capped at %v", delay, defaultMaxBackoff)
	}
	if delay := m.backoffDelay(1, &APIError{Status: 503}); delay != defaultMinBackoff/2 {
		t.Errorf("zero-jitter delay = %v, want %v", delay, defaultMinBackoff/2)
	}
}

type zeroReader struct{}

func (zeroReader) Read(p []byte) (int, error) {
	for i := range p {
		p[i] = 0
	}
	return len(p), nil
}
