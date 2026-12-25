package controlplane

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestNewClientBaseURLValidation(t *testing.T) {
	tests := []struct {
		name          string
		baseURL       string
		allowLoopback bool
		wantErr       bool
		wantSentinel  error
	}{
		{name: "empty", baseURL: "", wantErr: true},
		{name: "http public rejected by default", baseURL: "http://control.example.com", wantErr: true, wantSentinel: ErrInsecureBaseURL},
		{name: "http loopback rejected by default", baseURL: "http://127.0.0.1:8787", wantErr: true, wantSentinel: ErrInsecureBaseURL},
		{name: "localhost rejected by default", baseURL: "http://localhost:8787", wantErr: true, wantSentinel: ErrInsecureBaseURL},
		{name: "https accepted", baseURL: "https://control.example.com"},
		{name: "https trailing slash accepted", baseURL: "https://control.example.com/"},
		{name: "https path prefix accepted", baseURL: "https://control.example.com/api"},
		{name: "https ipv6 accepted", baseURL: "https://[2001:db8::1]:8443"},
		{name: "userinfo rejected", baseURL: "https://user:pass@control.example.com", wantErr: true},
		{name: "query rejected", baseURL: "https://control.example.com/?x=1", wantErr: true},
		{name: "fragment rejected", baseURL: "https://control.example.com/#frag", wantErr: true},
		{name: "wss rejected", baseURL: "wss://control.example.com", wantErr: true, wantSentinel: ErrInsecureBaseURL},
		{name: "ftp rejected", baseURL: "ftp://control.example.com", wantErr: true, wantSentinel: ErrInsecureBaseURL},
		{name: "missing host rejected", baseURL: "https:///v1", wantErr: true},
		{name: "loopback 127 allowed only when opted in", baseURL: "http://127.0.0.1:8787", allowLoopback: true},
		{name: "loopback ::1 allowed only when opted in", baseURL: "http://[::1]:8787", allowLoopback: true},
		{name: "localhost allowed only when opted in", baseURL: "http://localhost:8787", allowLoopback: true},
		{name: "remote http rejected even when opted in", baseURL: "http://control.example.com", allowLoopback: true, wantErr: true, wantSentinel: ErrInsecureBaseURL},
		{name: "private ip http rejected even when opted in", baseURL: "http://192.168.1.20:8787", allowLoopback: true, wantErr: true, wantSentinel: ErrInsecureBaseURL},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			client, err := NewClient(ClientOptions{BaseURL: tc.baseURL, AllowInsecureLoopback: tc.allowLoopback})
			if tc.wantErr {
				if err == nil {
					t.Fatalf("NewClient(%q) succeeded, want error", tc.baseURL)
				}
				if client != nil {
					t.Fatalf("NewClient(%q) returned a client alongside error", tc.baseURL)
				}
				if tc.wantSentinel != nil && !errors.Is(err, tc.wantSentinel) {
					t.Fatalf("NewClient(%q) error = %v, want errors.Is(%v)", tc.baseURL, err, tc.wantSentinel)
				}
				if strings.Contains(err.Error(), "pass") {
					t.Fatalf("NewClient error leaked credentials: %v", err)
				}
				return
			}
			if err != nil {
				t.Fatalf("NewClient(%q): %v", tc.baseURL, err)
			}
			if client == nil {
				t.Fatalf("NewClient(%q) returned nil client", tc.baseURL)
			}
		})
	}
}

func TestNewClientDoesNotMutateInjectedHTTPClient(t *testing.T) {
	injected := &http.Client{Timeout: 250 * time.Millisecond}
	client, err := NewClient(ClientOptions{
		BaseURL:               "http://127.0.0.1:1",
		AllowInsecureLoopback: true,
		HTTPClient:            injected,
	})
	if err != nil {
		t.Fatalf("NewClient: %v", err)
	}
	if injected.CheckRedirect != nil {
		t.Fatal("NewClient must not mutate the caller's http.Client")
	}
	if client.hc == injected {
		t.Fatal("NewClient must keep a shallow copy, not the caller's client")
	}
	if client.hc.Timeout != 250*time.Millisecond {
		t.Fatalf("injected timeout = %v, want 250ms preserved", client.hc.Timeout)
	}
	if client.hc.CheckRedirect == nil {
		t.Fatal("client copy must force a CheckRedirect policy")
	}
}

func TestClientBaseURLNormalization(t *testing.T) {
	requests := make(chan capturedRequest, 2)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests <- captureRequest(r)
		writeRawJSON(w, http.StatusOK, `{"serverId":"`+testServerUUID+`","hostToken":"`+testHostToken+`","hostTokenExpiresAt":"2026-12-25T09:00:00Z","livekitUrl":"wss://voice.example.com","iceServers":[]}`)
	}))
	defer srv.Close()

	for _, suffix := range []string{"/", "/api/"} {
		client := newTestClient(t, srv.URL+suffix, nil)
		if _, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", ""); err != nil {
			t.Fatalf("Enroll with base suffix %q: %v", suffix, err)
		}
		req := <-requests
		wantPath := "/v1/servers/register"
		if suffix != "/" {
			wantPath = "/api/v1/servers/register"
		}
		if req.Path != wantPath {
			t.Fatalf("base suffix %q: path = %q, want %q", suffix, req.Path, wantPath)
		}
	}
}

func TestEnrollSendsContractRequestAndParsesResponse(t *testing.T) {
	requests := make(chan capturedRequest, 4)
	response := validEnrollPayload()
	response["futureField"] = "ignored-by-clients"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests <- captureRequest(r)
		writeJSONPayload(t, w, http.StatusOK, response)
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	result, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "voice.example.com")
	if err != nil {
		t.Fatalf("Enroll: %v", err)
	}
	req := <-requests
	if req.Method != http.MethodPost {
		t.Errorf("method = %q, want POST", req.Method)
	}
	if req.Path != "/v1/servers/register" {
		t.Errorf("path = %q, want /v1/servers/register", req.Path)
	}
	if got := req.Header.Get("Authorization"); got != "Bearer "+testEnrollToken {
		t.Errorf("Authorization = %q, want EnrollmentBearer", got)
	}
	if got := req.Header.Get("X-Protocol-Version"); got != "1" {
		t.Errorf("X-Protocol-Version = %q, want 1", got)
	}
	if got := req.Header.Get("Content-Type"); got != "application/json" {
		t.Errorf("Content-Type = %q, want application/json", got)
	}
	if got := req.Header.Get("Accept"); got != "application/json" {
		t.Errorf("Accept = %q, want application/json", got)
	}
	if got := req.Header.Get("Idempotency-Key"); !uuid7TestRe.MatchString(got) {
		t.Errorf("Idempotency-Key = %q, want lowercase UUIDv7", got)
	} else if ms := uuid7Millis(t, got); ms != fixedTestNow().UnixMilli() {
		t.Errorf("Idempotency-Key timestamp = %d, want %d", ms, fixedTestNow().UnixMilli())
	}
	requestID := req.Header.Get("X-Request-Id")
	if !uuid7TestRe.MatchString(requestID) {
		t.Errorf("X-Request-Id = %q, want lowercase UUIDv7", requestID)
	}
	if requestID == req.Header.Get("Idempotency-Key") {
		t.Error("X-Request-Id and Idempotency-Key must be distinct UUIDs")
	}

	body := decodeJSONMap(t, req.Body)
	if len(body) != 2 {
		t.Fatalf("enroll body keys = %d (%s), want exactly livekitUrl and publicHost", len(body), string(req.Body))
	}
	if got := string(body["livekitUrl"]); got != `"wss://voice.example.com"` {
		t.Errorf("body.livekitUrl = %s", got)
	}
	if got := string(body["publicHost"]); got != `"voice.example.com"` {
		t.Errorf("body.publicHost = %s", got)
	}

	if result.ServerID != testServerUUID {
		t.Errorf("result.ServerID = %q, want %q", result.ServerID, testServerUUID)
	}
	if result.HostToken != testHostToken {
		t.Errorf("result.HostToken = %q, want %q", result.HostToken, testHostToken)
	}
	wantExpiry := time.Date(2026, 12, 25, 9, 0, 0, 0, time.UTC)
	if !result.HostTokenExpiresAt.Equal(wantExpiry) || result.HostTokenExpiresAt.Location() != time.UTC {
		t.Errorf("result.HostTokenExpiresAt = %v, want %v UTC", result.HostTokenExpiresAt, wantExpiry)
	}
	if result.LivekitURL != "wss://voice.example.com" {
		t.Errorf("result.LivekitURL = %q", result.LivekitURL)
	}
	if len(result.IceServers) != 1 || len(result.IceServers[0].URLs) != 1 || result.IceServers[0].URLs[0] != "stun:stun.example.com:3478" {
		t.Errorf("result.IceServers = %+v", result.IceServers)
	}

	// A second enrollment must use a fresh Idempotency-Key.
	if _, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", ""); err != nil {
		t.Fatalf("second Enroll: %v", err)
	}
	second := <-requests
	if first, next := req.Header.Get("Idempotency-Key"), second.Header.Get("Idempotency-Key"); first == next {
		t.Fatalf("Idempotency-Key reused between calls: %q", first)
	}
}

func TestEnrollOmitsPublicHostWhenEmpty(t *testing.T) {
	requests := make(chan capturedRequest, 2)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests <- captureRequest(r)
		writeJSONPayload(t, w, http.StatusOK, validEnrollPayload())
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	for _, publicHost := range []string{"", "   "} {
		if _, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", publicHost); err != nil {
			t.Fatalf("Enroll(publicHost=%q): %v", publicHost, err)
		}
		req := <-requests
		body := decodeJSONMap(t, req.Body)
		if _, ok := body["publicHost"]; ok {
			t.Fatalf("publicHost=%q: body must omit publicHost, got %s", publicHost, string(req.Body))
		}
		if _, ok := body["livekitUrl"]; !ok || len(body) != 1 {
			t.Fatalf("publicHost=%q: unexpected body %s", publicHost, string(req.Body))
		}
	}
}

func TestEnrollRejectsInvalidInputWithoutRequest(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	tests := []struct {
		name       string
		token      string
		livekitURL string
		publicHost string
		secret     string
	}{
		{name: "empty token", token: "", livekitURL: "wss://voice.example.com"},
		{name: "token with space", token: "bad token SECRETVALUE", livekitURL: "wss://voice.example.com", secret: "SECRETVALUE"},
		{name: "token with newline", token: "bad\ntoken-SECRETVALUE", livekitURL: "wss://voice.example.com", secret: "SECRETVALUE"},
		{name: "token too long", token: strings.Repeat("a", maxTokenValueLength+1), livekitURL: "wss://voice.example.com"},
		{name: "empty livekitUrl", token: testEnrollToken, livekitURL: ""},
		{name: "http livekitUrl", token: testEnrollToken, livekitURL: "http://voice.example.com"},
		{name: "livekitUrl with whitespace", token: testEnrollToken, livekitURL: "wss://voice.example.com/a b"},
		{name: "publicHost too long", token: testEnrollToken, livekitURL: "wss://voice.example.com", publicHost: strings.Repeat("h", maxPublicHostLength+1)},
		{name: "publicHost control char", token: testEnrollToken, livekitURL: "wss://voice.example.com", publicHost: "voice\x00.example.com"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			result, err := client.Enroll(context.Background(), tc.token, tc.livekitURL, tc.publicHost)
			if err == nil {
				t.Fatalf("Enroll succeeded with result %+v, want validation error", result)
			}
			if result != nil {
				t.Fatal("Enroll returned a result together with an error")
			}
			if !errors.Is(err, ErrInvalidArgument) {
				t.Fatalf("error = %v, want ErrInvalidArgument", err)
			}
			if !isPermanentError(err) {
				t.Fatalf("validation error must be permanent: %v", err)
			}
			if tc.secret != "" && strings.Contains(err.Error(), tc.secret) {
				t.Fatalf("validation error leaked token content: %v", err)
			}
			if strings.Contains(err.Error(), "bad token") {
				t.Fatalf("validation error echoed the token: %v", err)
			}
		})
	}
	if got := calls.Load(); got != 0 {
		t.Fatalf("invalid input triggered %d HTTP requests, want 0", got)
	}
}

func TestEnrollAPIErrorEnvelope(t *testing.T) {
	tests := []struct {
		name       string
		status     int
		code       string
		message    string
		retryAfter string
		wantRetry  bool
		wantDelay  time.Duration
	}{
		{name: "unauthorized", status: 401, code: "unauthorized", message: "Invalid enrollment token"},
		{name: "expired", status: 401, code: "expired", message: "Enrollment token has expired"},
		{name: "forbidden", status: 403, code: "forbidden", message: "Server is not active"},
		{name: "conflict", status: 409, code: "conflict", message: "Enrollment token has already been used"},
		{name: "idempotency conflict", status: 409, code: "idempotency_conflict", message: "Idempotency key reused"},
		{name: "validation error", status: 400, code: "validation_error", message: "Request validation failed"},
		{name: "unsupported version", status: 426, code: "unsupported_version", message: "Protocol version not supported"},
		{name: "rate limited", status: 429, code: "rate_limited", message: "Too many requests", retryAfter: "7", wantRetry: true, wantDelay: 7 * time.Second},
		{name: "request timeout", status: 408, code: "request_timeout", message: "Request timed out", wantRetry: true},
		{name: "internal error", status: 500, code: "internal_error", message: "Internal server error", wantRetry: true},
		{name: "service unavailable", status: 503, code: "service_unavailable", message: "Service temporarily unavailable", wantRetry: true},
		{name: "gateway timeout", status: 504, code: "gateway_timeout", message: "Upstream timeout", wantRetry: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.retryAfter != "" {
					w.Header().Set("Retry-After", tc.retryAfter)
				}
				writeAPIErrorResponse(t, w, tc.status, tc.code, tc.message)
			}))
			defer srv.Close()
			client := newTestClient(t, srv.URL, nil)

			result, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "voice.example.com")
			if err == nil || result != nil {
				t.Fatalf("Enroll = (%+v, %v), want API error", result, err)
			}
			var apiErr *APIError
			if !errors.As(err, &apiErr) {
				t.Fatalf("error type = %T (%v), want *APIError", err, err)
			}
			if apiErr.Status != tc.status {
				t.Errorf("Status = %d, want %d", apiErr.Status, tc.status)
			}
			if apiErr.Code != tc.code {
				t.Errorf("Code = %q, want %q", apiErr.Code, tc.code)
			}
			if apiErr.Message != tc.message {
				t.Errorf("Message = %q, want %q", apiErr.Message, tc.message)
			}
			if apiErr.RequestID != testRequestID {
				t.Errorf("RequestID = %q, want %q", apiErr.RequestID, testRequestID)
			}
			if apiErr.Retryable() != tc.wantRetry {
				t.Errorf("Retryable() = %v, want %v", apiErr.Retryable(), tc.wantRetry)
			}
			if isPermanentError(err) == tc.wantRetry {
				t.Errorf("isPermanentError = %v, want %v", !tc.wantRetry, tc.wantRetry)
			}
			if apiErr.RetryAfter != tc.wantDelay {
				t.Errorf("RetryAfter = %v, want %v", apiErr.RetryAfter, tc.wantDelay)
			}
			if strings.Contains(err.Error(), testEnrollToken) {
				t.Fatalf("error leaked enrollment token: %v", err)
			}
			if !strings.Contains(err.Error(), "controlplane: HTTP ") {
				t.Errorf("error text missing HTTP status prefix: %v", err)
			}
		})
	}
}

func TestEnrollErrorScrubsTokenAndSanitizesMessage(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		writeAPIErrorResponse(t, w, http.StatusUnauthorized, "unauthorized",
			"rejected "+testEnrollToken+"\nsecond line\r\n\tthird")
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	_, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "")
	var apiErr *APIError
	if !errors.As(err, &apiErr) {
		t.Fatalf("error = %v, want *APIError", err)
	}
	if strings.Contains(apiErr.Message, testEnrollToken) || strings.Contains(err.Error(), testEnrollToken) {
		t.Fatalf("message leaked enrollment token: %q", apiErr.Message)
	}
	if !strings.Contains(apiErr.Message, "[REDACTED]") {
		t.Errorf("message should mark the redacted token: %q", apiErr.Message)
	}
	if strings.ContainsAny(apiErr.Message, "\r\n\t") {
		t.Errorf("message must be single-line: %q", apiErr.Message)
	}
}

func TestEnrollErrorTruncatesLongMessage(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		writeAPIErrorResponse(t, w, http.StatusInternalServerError, "internal_error", strings.Repeat("x", 2000))
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	_, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "")
	var apiErr *APIError
	if !errors.As(err, &apiErr) {
		t.Fatalf("error = %v, want *APIError", err)
	}
	if len(apiErr.Message) > maxReasonLength {
		t.Fatalf("message length = %d, want <= %d", len(apiErr.Message), maxReasonLength)
	}
	if len(apiErr.Message) == 0 {
		t.Fatal("message must not be empty")
	}
}

func TestEnrollNonEnvelopeError(t *testing.T) {
	tests := []struct {
		name          string
		status        int
		body          string
		headerReqID   string
		wantRequestID string
		wantMessage   string
	}{
		{
			name:          "html gateway error with echoed token",
			status:        http.StatusBadGateway,
			body:          "<html>bad gateway " + testEnrollToken + "</html>",
			headerReqID:   testRequestID,
			wantRequestID: testRequestID,
			wantMessage:   "control plane returned HTTP 502",
		},
		{
			name:        "empty 500 body",
			status:      http.StatusInternalServerError,
			body:        "",
			wantMessage: "control plane returned HTTP 500",
		},
		{
			name:        "malformed envelope",
			status:      http.StatusBadRequest,
			body:        `{"error":`,
			wantMessage: "control plane returned HTTP 400",
		},
		{
			name:          "envelope without code",
			status:        http.StatusBadRequest,
			body:          `{"error":{"message":"something failed","requestId":"` + testRequestID + `"}}`,
			wantRequestID: testRequestID,
			wantMessage:   "something failed",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.headerReqID != "" {
					w.Header().Set("X-Request-Id", tc.headerReqID)
				}
				w.Header().Set("Content-Type", "text/html")
				w.WriteHeader(tc.status)
				_, _ = io.WriteString(w, tc.body)
			}))
			defer srv.Close()
			client := newTestClient(t, srv.URL, nil)

			_, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "")
			var apiErr *APIError
			if !errors.As(err, &apiErr) {
				t.Fatalf("error = %v, want *APIError", err)
			}
			if apiErr.Status != tc.status {
				t.Errorf("Status = %d, want %d", apiErr.Status, tc.status)
			}
			if apiErr.Code != CodeUnknown {
				t.Errorf("Code = %q, want %q", apiErr.Code, CodeUnknown)
			}
			if apiErr.Message != tc.wantMessage {
				t.Errorf("Message = %q, want %q", apiErr.Message, tc.wantMessage)
			}
			if apiErr.RequestID != tc.wantRequestID {
				t.Errorf("RequestID = %q, want %q", apiErr.RequestID, tc.wantRequestID)
			}
			if strings.Contains(err.Error(), testEnrollToken) || strings.Contains(err.Error(), "<html>") {
				t.Fatalf("error leaked response body: %v", err)
			}
		})
	}
}

func TestClientNeverFollowsRedirects(t *testing.T) {
	var targetHits atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		targetHits.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer target.Close()

	for _, status := range []int{http.StatusMovedPermanently, http.StatusFound, http.StatusSeeOther, http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		for _, injected := range []bool{false, true} {
			name := fmt.Sprintf("status=%d/injected=%v", status, injected)
			t.Run(name, func(t *testing.T) {
				srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					w.Header().Set("Location", target.URL+"/v1/servers/register")
					w.WriteHeader(status)
				}))
				defer srv.Close()
				mutate := func(opts *ClientOptions) {
					if injected {
						// Even a caller-supplied redirect policy must not make the
						// client forward Authorization to another location.
						opts.HTTPClient = &http.Client{
							CheckRedirect: func(*http.Request, []*http.Request) error { return nil },
						}
					}
				}
				client := newTestClient(t, srv.URL, mutate)
				before := targetHits.Load()

				_, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "")
				var apiErr *APIError
				if !errors.As(err, &apiErr) {
					t.Fatalf("error = %v, want *APIError", err)
				}
				if apiErr.Status != status {
					t.Errorf("Status = %d, want %d", apiErr.Status, status)
				}
				if apiErr.Code != CodeRedirectNotAllowed {
					t.Errorf("Code = %q, want %q", apiErr.Code, CodeRedirectNotAllowed)
				}
				if targetHits.Load() != before {
					t.Fatal("redirect target was contacted; Authorization may have leaked")
				}
				if strings.Contains(err.Error(), testEnrollToken) {
					t.Fatalf("error leaked enrollment token: %v", err)
				}
			})
		}
	}
	if got := targetHits.Load(); got != 0 {
		t.Fatalf("redirect target received %d requests, want 0", got)
	}
}

func TestEnrollTimeouts(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-time.After(300 * time.Millisecond):
		case <-r.Context().Done():
		}
		// Response is intentionally never written when the client timed out.
	}))
	defer srv.Close()

	t.Run("context deadline", func(t *testing.T) {
		client := newTestClient(t, srv.URL, nil)
		ctx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
		defer cancel()
		_, err := client.Enroll(ctx, testEnrollToken, "wss://voice.example.com", "")
		var transportErr *TransportError
		if !errors.As(err, &transportErr) {
			t.Fatalf("error = %v (%T), want *TransportError", err, err)
		}
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Errorf("errors.Is(err, context.DeadlineExceeded) = false: %v", err)
		}
		if isPermanentError(err) {
			t.Error("timeout must be classified as retryable")
		}
		if strings.Contains(err.Error(), testEnrollToken) {
			t.Fatalf("timeout error leaked token: %v", err)
		}
	})

	t.Run("http client timeout", func(t *testing.T) {
		injected := &http.Client{Timeout: 40 * time.Millisecond}
		client := newTestClient(t, srv.URL, func(opts *ClientOptions) {
			opts.HTTPClient = injected
		})
		_, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "")
		var transportErr *TransportError
		if !errors.As(err, &transportErr) {
			t.Fatalf("error = %v (%T), want *TransportError", err, err)
		}
		lower := strings.ToLower(err.Error())
		if !strings.Contains(lower, "timeout") && !strings.Contains(lower, "deadline") {
			t.Errorf("timeout error text = %q, want mention of timeout/deadline", err.Error())
		}
		if injected.CheckRedirect != nil {
			t.Error("caller's http.Client was mutated")
		}
		if strings.Contains(err.Error(), testEnrollToken) {
			t.Fatalf("timeout error leaked token: %v", err)
		}
	})
}

func TestEnrollMalformedSuccessResponses(t *testing.T) {
	validExpiry := "2026-12-25T09:00:00Z"
	tests := []struct {
		name string
		body string
	}{
		{name: "not json", body: "not json " + testEnrollToken},
		{name: "empty body", body: ""},
		{name: "wrong field type", body: `{"serverId":123}`},
		{name: "missing serverId", body: `{"hostToken":"` + testHostToken + `","hostTokenExpiresAt":"` + validExpiry + `","livekitUrl":"wss://voice.example.com","iceServers":[]}`},
		{name: "invalid serverId", body: `{"serverId":"not-a-uuid","hostToken":"` + testHostToken + `","hostTokenExpiresAt":"` + validExpiry + `","livekitUrl":"wss://voice.example.com","iceServers":[]}`},
		{name: "missing hostToken", body: `{"serverId":"` + testServerUUID + `","hostTokenExpiresAt":"` + validExpiry + `","livekitUrl":"wss://voice.example.com","iceServers":[]}`},
		{name: "hostToken with whitespace", body: `{"serverId":"` + testServerUUID + `","hostToken":"bad token value","hostTokenExpiresAt":"` + validExpiry + `","livekitUrl":"wss://voice.example.com","iceServers":[]}`},
		{name: "non-UTC expiry", body: `{"serverId":"` + testServerUUID + `","hostToken":"` + testHostToken + `","hostTokenExpiresAt":"2026-12-25T09:00:00+08:00","livekitUrl":"wss://voice.example.com","iceServers":[]}`},
		{name: "invalid expiry", body: `{"serverId":"` + testServerUUID + `","hostToken":"` + testHostToken + `","hostTokenExpiresAt":"2026-02-30T09:00:00Z","livekitUrl":"wss://voice.example.com","iceServers":[]}`},
		{name: "non-wss livekitUrl", body: `{"serverId":"` + testServerUUID + `","hostToken":"` + testHostToken + `","hostTokenExpiresAt":"` + validExpiry + `","livekitUrl":"https://voice.example.com","iceServers":[]}`},
		{name: "oversized body", body: strings.Repeat("a", maxResponseBodyBytes+1)},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusOK)
				_, _ = io.WriteString(w, tc.body)
			}))
			defer srv.Close()
			client := newTestClient(t, srv.URL, nil)

			result, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "")
			if err == nil || result != nil {
				t.Fatalf("Enroll = (%+v, %v), want ProtocolError", result, err)
			}
			var protoErr *ProtocolError
			if !errors.As(err, &protoErr) {
				t.Fatalf("error = %v (%T), want *ProtocolError", err, err)
			}
			if isPermanentError(err) {
				t.Errorf("protocol errors are expected to be retryable, got permanent: %v", err)
			}
			if strings.Contains(err.Error(), testEnrollToken) {
				t.Fatalf("protocol error leaked token: %v", err)
			}
			if tc.name == "not json" && strings.Contains(err.Error(), "not json") {
				t.Fatalf("protocol error leaked raw response body: %v", err)
			}
		})
	}
}

func TestHeartbeatSendsContractRequestAndParsesResponse(t *testing.T) {
	requests := make(chan capturedRequest, 4)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests <- captureRequest(r)
		writeRawJSON(w, http.StatusOK, `{"serverId":"`+testServerUUID+`","status":"online","nextHeartbeatSeconds":30,"serverTime":"2026-12-25T08:05:01.5Z","futureField":1}`)
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	result, err := client.Heartbeat(context.Background(), testServerUUID, testHostToken, HeartbeatRequest{
		LivekitHealthy: true,
		OnlineUsers:    intPtr(3),
		ActiveRooms:    intPtr(0),
	})
	if err != nil {
		t.Fatalf("Heartbeat: %v", err)
	}
	req := <-requests
	if req.Method != http.MethodPost {
		t.Errorf("method = %q, want POST", req.Method)
	}
	if req.Path != "/v1/servers/"+testServerUUID+"/heartbeat" {
		t.Errorf("path = %q", req.Path)
	}
	if got := req.Header.Get("Authorization"); got != "Bearer "+testHostToken {
		t.Errorf("Authorization = %q, want HostBearer", got)
	}
	if got := req.Header.Get("X-Protocol-Version"); got != "1" {
		t.Errorf("X-Protocol-Version = %q, want 1", got)
	}
	if got := req.Header.Get("Idempotency-Key"); got != "" {
		t.Errorf("heartbeat must not send Idempotency-Key, got %q", got)
	}
	if got := req.Header.Get("Content-Type"); got != "application/json" {
		t.Errorf("Content-Type = %q, want application/json", got)
	}
	if got := req.Header.Get("X-Request-Id"); !uuid7TestRe.MatchString(got) {
		t.Errorf("X-Request-Id = %q, want UUIDv7", got)
	}

	body := decodeJSONMap(t, req.Body)
	if len(body) != 4 {
		t.Fatalf("heartbeat body keys = %d (%s), want 4", len(body), string(req.Body))
	}
	if got := string(body["livekitHealthy"]); got != "true" {
		t.Errorf("body.livekitHealthy = %s, want true", got)
	}
	if got := string(body["onlineUsers"]); got != "3" {
		t.Errorf("body.onlineUsers = %s, want 3", got)
	}
	if got := string(body["activeRooms"]); got != "0" {
		t.Errorf("body.activeRooms = %s, want 0 (pointer to zero must be serialized)", got)
	}
	wantTime := fixedTestNow().UTC().Format(time.RFC3339Nano)
	if got := string(body["serverTime"]); got != fmt.Sprintf("%q", wantTime) {
		t.Errorf("body.serverTime = %s, want %q", got, wantTime)
	}

	if result.ServerID != testServerUUID || result.Status != "online" || result.NextHeartbeatSeconds != 30 {
		t.Errorf("result = %+v", result)
	}
	wantServerTime := time.Date(2026, 12, 25, 8, 5, 1, 500000000, time.UTC)
	if !result.ServerTime.Equal(wantServerTime) || result.ServerTime.Location() != time.UTC {
		t.Errorf("result.ServerTime = %v, want %v UTC", result.ServerTime, wantServerTime)
	}

	// Explicit non-UTC ServerTime is normalized to UTC, and nil counters are omitted.
	explicit := time.Date(2026, 12, 25, 16, 5, 0, 0, time.FixedZone("UTC+8", 8*3600))
	if _, err := client.Heartbeat(context.Background(), testServerUUID, testHostToken, HeartbeatRequest{
		LivekitHealthy: false,
		ServerTime:     explicit,
	}); err != nil {
		t.Fatalf("second Heartbeat: %v", err)
	}
	second := <-requests
	secondBody := decodeJSONMap(t, second.Body)
	if len(secondBody) != 2 {
		t.Fatalf("heartbeat body keys = %d (%s), want livekitHealthy and serverTime only", len(secondBody), string(second.Body))
	}
	if _, ok := secondBody["onlineUsers"]; ok {
		t.Error("nil onlineUsers must be omitted")
	}
	if _, ok := secondBody["activeRooms"]; ok {
		t.Error("nil activeRooms must be omitted")
	}
	if got := string(secondBody["livekitHealthy"]); got != "false" {
		t.Errorf("body.livekitHealthy = %s, want false", got)
	}
	if got := string(secondBody["serverTime"]); got != `"2026-12-25T08:05:00Z"` {
		t.Errorf("body.serverTime = %s, want UTC-normalized Z timestamp", got)
	}
}

func TestHeartbeatRejectsInvalidInputWithoutRequest(t *testing.T) {
	var calls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	tests := []struct {
		name      string
		serverID  string
		hostToken string
		request   HeartbeatRequest
		secret    string
	}{
		{name: "empty serverId", serverID: "", hostToken: testHostToken},
		{name: "non-uuid serverId", serverID: "abc", hostToken: testHostToken},
		{name: "uppercase serverId", serverID: "019A0000-0000-7000-8000-000000000003", hostToken: testHostToken},
		{name: "path traversal serverId", serverID: "../servers/register", hostToken: testHostToken},
		{name: "empty hostToken", serverID: testServerUUID, hostToken: ""},
		{name: "hostToken with space", serverID: testServerUUID, hostToken: "host token SECRETVALUE", secret: "SECRETVALUE"},
		{name: "negative onlineUsers", serverID: testServerUUID, hostToken: testHostToken, request: HeartbeatRequest{OnlineUsers: intPtr(-1)}},
		{name: "negative activeRooms", serverID: testServerUUID, hostToken: testHostToken, request: HeartbeatRequest{ActiveRooms: intPtr(-1)}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			result, err := client.Heartbeat(context.Background(), tc.serverID, tc.hostToken, tc.request)
			if err == nil || result != nil {
				t.Fatalf("Heartbeat = (%+v, %v), want validation error", result, err)
			}
			if !errors.Is(err, ErrInvalidArgument) {
				t.Fatalf("error = %v, want ErrInvalidArgument", err)
			}
			if tc.secret != "" && strings.Contains(err.Error(), tc.secret) {
				t.Fatalf("error leaked host token: %v", err)
			}
		})
	}
	if got := calls.Load(); got != 0 {
		t.Fatalf("invalid input triggered %d HTTP requests, want 0", got)
	}
}

func TestHeartbeatErrorMapping(t *testing.T) {
	tests := []struct {
		name       string
		status     int
		code       string
		message    string
		envelope   bool
		retryAfter string
		wantCode   string
		wantRetry  bool
		wantDelay  time.Duration
	}{
		{name: "expired host token", status: 401, code: "expired", message: "Host token has expired", envelope: true, wantCode: "expired"},
		{name: "invalid host token", status: 401, code: "unauthorized", message: "Invalid host token", envelope: true, wantCode: "unauthorized"},
		{name: "suspended server", status: 403, code: "forbidden", message: "Server is suspended", envelope: true, wantCode: "forbidden"},
		{name: "deleted server", status: 404, code: "not_found", message: "Server not found", envelope: true, wantCode: "not_found"},
		{name: "gone credential", status: 410, envelope: false, wantCode: CodeUnknown},
		{name: "bad request", status: 400, code: "validation_error", message: "Request validation failed", envelope: true, wantCode: "validation_error"},
		{name: "unsupported version", status: 426, code: "unsupported_version", message: "Unsupported protocol version", envelope: true, wantCode: "unsupported_version"},
		{name: "rate limited", status: 429, code: "rate_limited", message: "Too many requests", envelope: true, retryAfter: "12", wantCode: "rate_limited", wantRetry: true, wantDelay: 12 * time.Second},
		{name: "service unavailable", status: 503, code: "service_unavailable", message: "Service unavailable", envelope: true, wantCode: "service_unavailable", wantRetry: true},
		{name: "internal error", status: 500, code: "internal_error", message: "Internal server error", envelope: true, wantCode: "internal_error", wantRetry: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.retryAfter != "" {
					w.Header().Set("Retry-After", tc.retryAfter)
				}
				if tc.envelope {
					// Echo the host token to prove the client scrubs it.
					writeAPIErrorResponse(t, w, tc.status, tc.code, tc.message+" token="+testHostToken)
					return
				}
				w.WriteHeader(tc.status)
			}))
			defer srv.Close()
			client := newTestClient(t, srv.URL, nil)

			result, err := client.Heartbeat(context.Background(), testServerUUID, testHostToken, HeartbeatRequest{LivekitHealthy: true})
			if err == nil || result != nil {
				t.Fatalf("Heartbeat = (%+v, %v), want API error", result, err)
			}
			var apiErr *APIError
			if !errors.As(err, &apiErr) {
				t.Fatalf("error = %v (%T), want *APIError", err, err)
			}
			if apiErr.Status != tc.status {
				t.Errorf("Status = %d, want %d", apiErr.Status, tc.status)
			}
			if apiErr.Code != tc.wantCode {
				t.Errorf("Code = %q, want %q", apiErr.Code, tc.wantCode)
			}
			if apiErr.Retryable() != tc.wantRetry {
				t.Errorf("Retryable() = %v, want %v", apiErr.Retryable(), tc.wantRetry)
			}
			if isPermanentError(err) == tc.wantRetry {
				t.Errorf("isPermanentError = %v, want %v", !tc.wantRetry, tc.wantRetry)
			}
			if apiErr.RetryAfter != tc.wantDelay {
				t.Errorf("RetryAfter = %v, want %v", apiErr.RetryAfter, tc.wantDelay)
			}
			if strings.Contains(err.Error(), testHostToken) {
				t.Fatalf("error leaked host token: %v", err)
			}
			if tc.envelope && !strings.Contains(apiErr.Message, "[REDACTED]") {
				t.Errorf("echoed token should be redacted in message: %q", apiErr.Message)
			}
		})
	}
}

func TestHeartbeatMalformedSuccessResponses(t *testing.T) {
	tests := []struct {
		name string
		body string
	}{
		{name: "not json", body: "garbage"},
		{name: "mismatched serverId", body: `{"serverId":"019a0000-0000-7000-8000-000000000099","status":"online","nextHeartbeatSeconds":30,"serverTime":"2026-12-25T08:05:00Z"}`},
		{name: "invalid serverId", body: `{"serverId":"abc","status":"online","nextHeartbeatSeconds":30,"serverTime":"2026-12-25T08:05:00Z"}`},
		{name: "status offline", body: `{"serverId":"` + testServerUUID + `","status":"offline","nextHeartbeatSeconds":30,"serverTime":"2026-12-25T08:05:00Z"}`},
		{name: "negative nextHeartbeatSeconds", body: `{"serverId":"` + testServerUUID + `","status":"online","nextHeartbeatSeconds":-1,"serverTime":"2026-12-25T08:05:00Z"}`},
		{name: "missing serverTime", body: `{"serverId":"` + testServerUUID + `","status":"online","nextHeartbeatSeconds":30}`},
		{name: "non-UTC serverTime", body: `{"serverId":"` + testServerUUID + `","status":"online","nextHeartbeatSeconds":30,"serverTime":"2026-12-25T08:05:00+08:00"}`},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				writeRawJSON(w, http.StatusOK, tc.body)
			}))
			defer srv.Close()
			client := newTestClient(t, srv.URL, nil)

			result, err := client.Heartbeat(context.Background(), testServerUUID, testHostToken, HeartbeatRequest{LivekitHealthy: true})
			if err == nil || result != nil {
				t.Fatalf("Heartbeat = (%+v, %v), want ProtocolError", result, err)
			}
			var protoErr *ProtocolError
			if !errors.As(err, &protoErr) {
				t.Fatalf("error = %v (%T), want *ProtocolError", err, err)
			}
			if strings.Contains(err.Error(), testHostToken) {
				t.Fatalf("protocol error leaked token: %v", err)
			}
		})
	}
}

func TestHeartbeatZeroNextHeartbeatIsAccepted(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		writeRawJSON(w, http.StatusOK, `{"serverId":"`+testServerUUID+`","status":"online","nextHeartbeatSeconds":0,"serverTime":"2026-12-25T08:05:00Z"}`)
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	result, err := client.Heartbeat(context.Background(), testServerUUID, testHostToken, HeartbeatRequest{LivekitHealthy: true})
	if err != nil {
		t.Fatalf("Heartbeat: %v", err)
	}
	if result.NextHeartbeatSeconds != 0 {
		t.Fatalf("NextHeartbeatSeconds = %d, want 0 (treated as absent by the manager)", result.NextHeartbeatSeconds)
	}
}

func TestHeartbeatRejectsRedirect(t *testing.T) {
	var targetHits atomic.Int32
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		targetHits.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer target.Close()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Location", target.URL+"/steal")
		w.WriteHeader(http.StatusTemporaryRedirect)
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, nil)

	_, err := client.Heartbeat(context.Background(), testServerUUID, testHostToken, HeartbeatRequest{LivekitHealthy: true})
	var apiErr *APIError
	if !errors.As(err, &apiErr) || apiErr.Status != http.StatusTemporaryRedirect || apiErr.Code != CodeRedirectNotAllowed {
		t.Fatalf("error = %v, want redirect APIError", err)
	}
	if targetHits.Load() != 0 {
		t.Fatalf("redirect target received %d requests, want 0", targetHits.Load())
	}
}

func TestClientDebugLogsDoNotContainTokens(t *testing.T) {
	buf := &lockedBuffer{}
	logger := slog.New(slog.NewTextHandler(buf, &slog.HandlerOptions{Level: slog.LevelDebug}))
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == enrollPath {
			writeJSONPayload(t, w, http.StatusOK, validEnrollPayload())
			return
		}
		writeJSONPayload(t, w, http.StatusOK, validHeartbeatPayload(30))
	}))
	defer srv.Close()
	client := newTestClient(t, srv.URL, func(opts *ClientOptions) { opts.Logger = logger })

	if _, err := client.Enroll(context.Background(), testEnrollToken, "wss://voice.example.com", "voice.example.com"); err != nil {
		t.Fatalf("Enroll: %v", err)
	}
	if _, err := client.Heartbeat(context.Background(), testServerUUID, testHostToken, HeartbeatRequest{LivekitHealthy: true}); err != nil {
		t.Fatalf("Heartbeat: %v", err)
	}
	logged := buf.String()
	if logged == "" {
		t.Fatal("expected debug log output")
	}
	for _, want := range []string{"op=enroll", "op=heartbeat", "status=200", "path=/v1/servers/register"} {
		if !strings.Contains(logged, want) {
			t.Errorf("logs missing %q: %s", want, logged)
		}
	}
	for _, secret := range []string{testEnrollToken, testHostToken, "Bearer ", "Authorization"} {
		if strings.Contains(logged, secret) {
			t.Fatalf("client logs leaked %q: %s", secret, logged)
		}
	}
}

func TestParseRFC3339UTC(t *testing.T) {
	valid := map[string]time.Time{
		"2026-12-25T08:05:00Z":           time.Date(2026, 12, 25, 8, 5, 0, 0, time.UTC),
		"2026-12-25T08:05:00.5Z":         time.Date(2026, 12, 25, 8, 5, 0, 500000000, time.UTC),
		"2026-12-25T08:05:00.123456789Z": time.Date(2026, 12, 25, 8, 5, 0, 123456789, time.UTC),
	}
	for input, want := range valid {
		got, err := parseRFC3339UTC(input)
		if err != nil {
			t.Errorf("parseRFC3339UTC(%q): %v", input, err)
			continue
		}
		if !got.Equal(want) {
			t.Errorf("parseRFC3339UTC(%q) = %v, want %v", input, got, want)
		}
	}
	invalid := []string{
		"",
		"2026-12-25T08:05:00+08:00",
		"2026-12-25T08:05:00",
		"2026-12-25T08:05:00.1234567890Z",
		"2026-13-01T08:05:00Z",
		"2026-12-25 08:05:00Z",
	}
	for _, input := range invalid {
		if _, err := parseRFC3339UTC(input); err == nil {
			t.Errorf("parseRFC3339UTC(%q) succeeded, want error", input)
		}
	}
}

func TestSanitizeText(t *testing.T) {
	secret := "super-secret-token-value"
	tests := []struct {
		name   string
		input  string
		max    int
		secret string
		want   string
	}{
		{name: "redacts secret", input: "failed with " + secret + " here", max: 512, secret: secret, want: "failed with [REDACTED] here"},
		{name: "collapses control and whitespace", input: "line1\nline2\r\n\tline3  ", max: 512, want: "line1 line2 line3"},
		{name: "truncates", input: strings.Repeat("x", 20), max: 10, want: "xxxxxxxxxx"},
		{name: "truncates on rune boundary", input: "abcdefghij" + strings.Repeat("é", 10), max: 11, want: "abcdefghij"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := sanitizeText(tc.input, tc.max, tc.secret); got != tc.want {
				t.Fatalf("sanitizeText() = %q, want %q", got, tc.want)
			}
		})
	}
}
