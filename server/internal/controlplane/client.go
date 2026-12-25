package controlplane

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const (
	// ProtocolVersion is the API protocol version sent in X-Protocol-Version.
	ProtocolVersion = 1

	// DefaultHTTPTimeout is the overall timeout applied to a single
	// control-plane request when the caller does not configure one.
	DefaultHTTPTimeout = 10 * time.Second

	// maxResponseBodyBytes bounds how much of a control-plane response is read.
	// Contract responses are small; this keeps a hostile or broken endpoint from
	// exhausting host memory.
	maxResponseBodyBytes = 1 << 20

	enrollPath          = "/v1/servers/register"
	serversPathPrefix   = "/v1/servers/"
	heartbeatPathSuffix = "/heartbeat"
	clientUserAgent     = "zfvoice-host/controlplane-v1"
)

var (
	// bearerValueRe mirrors the worker's Authorization bearer token grammar
	// (control-plane/worker/src/auth/tokens.js). It rejects whitespace and
	// control characters so a token can never inject headers.
	bearerValueRe = regexp.MustCompile(`^[A-Za-z0-9\-._~+/]+=*$`)
	// wssURLRe mirrors the contract's Server.livekitUrl pattern (^wss://[^\s]+$).
	wssURLRe = regexp.MustCompile(`^wss://[^\s]+$`)
	// rfc3339UTCRe mirrors docs/contracts/schemas/common.json#/$defs/rfc3339Utc.
	rfc3339UTCRe = regexp.MustCompile(`^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$`)
)

// ClientOptions configures a Client.
type ClientOptions struct {
	// BaseURL is the control-plane base URL, e.g. "https://control.example.com".
	// It must be https. Optional trailing path prefixes are preserved; userinfo,
	// queries and fragments are rejected. Error messages never echo the raw value.
	BaseURL string
	// AllowInsecureLoopback permits plain http:// BaseURL values for loopback
	// hosts only (127.0.0.0/8, ::1, localhost). It exists exclusively so tests
	// can point the client at net/http/httptest servers; production wiring must
	// leave it false.
	AllowInsecureLoopback bool
	// HTTPClient is an optional caller-supplied client. The Client shallow-copies
	// it (the caller's value is never mutated), defaults a zero Timeout to
	// DefaultHTTPTimeout, and always replaces CheckRedirect so redirects are
	// never followed.
	HTTPClient *http.Client
	// Now supplies the current time for Idempotency-Key / X-Request-Id UUIDv7
	// timestamps and for the default heartbeat serverTime. Defaults to time.Now.
	Now func() time.Time
	// Rand supplies randomness for UUIDv7 generation. Defaults to crypto/rand.Reader.
	Rand io.Reader
	// Logger receives debug-level request completion records (operation, method,
	// path, HTTP status, duration). Tokens, headers and bodies are never logged.
	// Nil disables client logging.
	Logger *slog.Logger
}

// Client talks to the control-plane enrollment and heartbeat endpoints.
// It is safe for concurrent use by multiple goroutines.
type Client struct {
	baseURL *url.URL
	hc      *http.Client
	now     func() time.Time
	rand    io.Reader
	logger  *slog.Logger
}

// NewClient validates opts and builds a Client.
func NewClient(opts ClientOptions) (*Client, error) {
	baseURL, err := validateBaseURL(opts.BaseURL, opts.AllowInsecureLoopback)
	if err != nil {
		return nil, err
	}
	now := opts.Now
	if now == nil {
		now = time.Now
	}
	randReader := opts.Rand
	if randReader == nil {
		randReader = rand.Reader
	}

	// Shallow copy so the caller's *http.Client is never mutated and redirects
	// can never be followed, regardless of the injected redirect policy.
	var hc http.Client
	if opts.HTTPClient != nil {
		hc = *opts.HTTPClient
	}
	if hc.Timeout <= 0 {
		hc.Timeout = DefaultHTTPTimeout
	}
	hc.CheckRedirect = func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}
	return &Client{
		baseURL: baseURL,
		hc:      &hc,
		now:     now,
		rand:    randReader,
		logger:  opts.Logger,
	}, nil
}

// validateBaseURL enforces the https-only rule (loopback http only when
// explicitly allowed for tests) and rejects URL parts that could smuggle
// credentials or unrelated request parameters.
func validateBaseURL(raw string, allowInsecureLoopback bool) (*url.URL, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, errors.New("controlplane: base URL is required")
	}
	u, err := url.Parse(raw)
	if err != nil {
		return nil, errors.New("controlplane: base URL is not a valid URL")
	}
	if u.Opaque != "" {
		return nil, errors.New("controlplane: base URL must be an absolute hierarchical URL")
	}
	if u.User != nil {
		return nil, errors.New("controlplane: base URL must not contain credentials")
	}
	if u.RawQuery != "" || u.ForceQuery || u.Fragment != "" {
		return nil, errors.New("controlplane: base URL must not contain a query or fragment")
	}
	if u.Host == "" || u.Hostname() == "" {
		return nil, errors.New("controlplane: base URL must include a host")
	}
	switch u.Scheme {
	case "https":
	case "http":
		if !allowInsecureLoopback {
			return nil, fmt.Errorf("%w: plain http is rejected; set AllowInsecureLoopback only for loopback tests", ErrInsecureBaseURL)
		}
		if !isLoopbackHost(u.Hostname()) {
			return nil, fmt.Errorf("%w: AllowInsecureLoopback only permits loopback hosts (127.0.0.0/8, ::1, localhost)", ErrInsecureBaseURL)
		}
	default:
		return nil, fmt.Errorf("%w: unsupported scheme %q", ErrInsecureBaseURL, u.Scheme)
	}
	u.Path = strings.TrimRight(u.Path, "/")
	u.RawPath = ""
	return u, nil
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// IceServer is a STUN server entry returned by enrollment (contract IceServer).
// v1 only permits stun:/stuns: URLs; TURN is not supported.
type IceServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username,omitempty"`
	Credential string   `json:"credential,omitempty"`
}

// EnrollResult is the parsed ServerHostEnrollmentResult returned by
// POST /v1/servers/register. HostToken is a secret: it is only intended to be
// handed to a CredentialStore and presented back to the control plane.
type EnrollResult struct {
	ServerID           string
	HostToken          string
	HostTokenExpiresAt time.Time
	LivekitURL         string
	IceServers         []IceServer
}

// HeartbeatRequest is the contract ServerHeartbeat payload. Optional counters
// are pointers so "omitted" is distinguished from a real zero.
type HeartbeatRequest struct {
	LivekitHealthy bool
	// ServerTime is formatted as RFC3339 UTC (time.RFC3339Nano). Zero means
	// "now" according to the Client's configured clock.
	ServerTime  time.Time
	OnlineUsers *int
	ActiveRooms *int
}

// HeartbeatResult is the parsed HeartbeatResult returned by
// POST /v1/servers/{serverId}/heartbeat. NextHeartbeatSeconds is 0 when the
// server omitted the field or sent 0 (the manager then keeps its current
// interval).
type HeartbeatResult struct {
	ServerID             string
	Status               string
	NextHeartbeatSeconds int
	ServerTime           time.Time
}

// enrollRequestWire mirrors docs/contracts/schemas/requests.json#/$defs/HostEnrollRequest.
type enrollRequestWire struct {
	LivekitURL string  `json:"livekitUrl"`
	PublicHost *string `json:"publicHost,omitempty"`
}

// enrollResponseWire mirrors server.json#/$defs/ServerHostEnrollmentResult.
type enrollResponseWire struct {
	ServerID           string      `json:"serverId"`
	HostToken          string      `json:"hostToken"`
	HostTokenExpiresAt string      `json:"hostTokenExpiresAt"`
	LivekitURL         string      `json:"livekitUrl"`
	IceServers         []IceServer `json:"iceServers"`
}

// heartbeatRequestWire mirrors docs/contracts/schemas/heartbeat.json.
type heartbeatRequestWire struct {
	LivekitHealthy bool   `json:"livekitHealthy"`
	ServerTime     string `json:"serverTime"`
	OnlineUsers    *int   `json:"onlineUsers,omitempty"`
	ActiveRooms    *int   `json:"activeRooms,omitempty"`
}

// heartbeatResponseWire mirrors heartbeat.json#/$defs/HeartbeatResult.
type heartbeatResponseWire struct {
	ServerID             string `json:"serverId"`
	Status               string `json:"status"`
	NextHeartbeatSeconds int    `json:"nextHeartbeatSeconds"`
	ServerTime           string `json:"serverTime"`
}

// requestSpec describes one POST request issued by the Client.
type requestSpec struct {
	op             string
	path           string
	token          string
	idempotencyKey string // only enroll sends this; heartbeat is idempotency not-required
	body           any
	secrets        []string
}

// Enroll performs a single POST /v1/servers/register attempt with the
// one-time enrollment token.
//
// It sends Authorization: Bearer <enrollmentToken>, X-Protocol-Version: 1, a
// fresh UUIDv7 Idempotency-Key, and a JSON body containing livekitUrl and,
// when non-empty, publicHost. The enrollment token is single-use on the server,
// so Enroll itself never retries; callers that choose to retry must bound the
// number of attempts (Manager does).
//
// Errors:
//   - ErrInvalidArgument for empty/malformed tokens or LiveKit URL / publicHost
//     validation failures (no request is sent);
//   - *APIError for non-200 responses (envelope code/message scrubbed of the token);
//   - *TransportError for network failures/timeouts (errors.Is see context);
//   - *ProtocolError for a 200 response that violates the contract.
//
// Returned errors never contain the enrollment token.
func (c *Client) Enroll(ctx context.Context, enrollmentToken, livekitURL, publicHost string) (*EnrollResult, error) {
	if err := validateBearerTokenValue("enrollmentToken", enrollmentToken); err != nil {
		return nil, err
	}
	livekitURL, err := normalizeLiveKitURL(livekitURL)
	if err != nil {
		return nil, err
	}
	publicHost, err = normalizePublicHost(publicHost)
	if err != nil {
		return nil, err
	}
	idempotencyKey, err := generateUUIDv7(c.now(), c.rand)
	if err != nil {
		// Entropy failures are transient infrastructure problems, not invalid
		// arguments; the manager may retry (bounded) and recovers on its own.
		return nil, fmt.Errorf("controlplane: generate Idempotency-Key for enroll: %v", sanitizeText(err.Error(), maxReasonLength, enrollmentToken))
	}
	payload := enrollRequestWire{LivekitURL: livekitURL}
	if publicHost != "" {
		host := publicHost
		payload.PublicHost = &host
	}

	var wire enrollResponseWire
	spec := requestSpec{
		op:             "enroll",
		path:           enrollPath,
		token:          enrollmentToken,
		idempotencyKey: idempotencyKey,
		body:           payload,
		secrets:        []string{enrollmentToken},
	}
	if err := c.doJSON(ctx, spec, &wire); err != nil {
		return nil, err
	}

	if !isUUIDv7(wire.ServerID) {
		return nil, &ProtocolError{Op: "enroll", Reason: "serverId is missing or is not a lowercase UUIDv7"}
	}
	if !isValidTokenValue(wire.HostToken) {
		return nil, &ProtocolError{Op: "enroll", Reason: "hostToken is missing or has an invalid format"}
	}
	expiresAt, err := parseRFC3339UTC(wire.HostTokenExpiresAt)
	if err != nil {
		return nil, &ProtocolError{Op: "enroll", Reason: "hostTokenExpiresAt is not an RFC3339 UTC timestamp"}
	}
	if !isLiveKitURL(wire.LivekitURL) {
		return nil, &ProtocolError{Op: "enroll", Reason: "livekitUrl is not a wss:// URL"}
	}
	iceServers := wire.IceServers
	if iceServers == nil {
		iceServers = []IceServer{}
	}
	return &EnrollResult{
		ServerID:           wire.ServerID,
		HostToken:          wire.HostToken,
		HostTokenExpiresAt: expiresAt,
		LivekitURL:         wire.LivekitURL,
		IceServers:         iceServers,
	}, nil
}

// Heartbeat performs a single POST /v1/servers/{serverId}/heartbeat request
// using the host token bound to serverID.
//
// It sends Authorization: Bearer <hostToken>, X-Protocol-Version: 1 (no
// Idempotency-Key: heartbeat is idempotency not-required) and the contract
// ServerHeartbeat JSON body. A zero request.ServerTime is replaced by the
// client clock; the value is always serialized as RFC3339 UTC ending in "Z".
//
// Errors follow the same classification as Enroll; returned errors never
// contain the host token.
func (c *Client) Heartbeat(ctx context.Context, serverID, hostToken string, request HeartbeatRequest) (*HeartbeatResult, error) {
	if !isUUIDv7(serverID) {
		return nil, fmt.Errorf("%w: serverId must be a lowercase UUIDv7", ErrInvalidArgument)
	}
	if err := validateBearerTokenValue("hostToken", hostToken); err != nil {
		return nil, err
	}
	serverTime := request.ServerTime
	if serverTime.IsZero() {
		serverTime = c.now()
	}
	wireRequest := heartbeatRequestWire{
		LivekitHealthy: request.LivekitHealthy,
		ServerTime:     serverTime.UTC().Format(time.RFC3339Nano),
	}
	if request.OnlineUsers != nil {
		if *request.OnlineUsers < 0 {
			return nil, fmt.Errorf("%w: onlineUsers must be non-negative", ErrInvalidArgument)
		}
		value := *request.OnlineUsers
		wireRequest.OnlineUsers = &value
	}
	if request.ActiveRooms != nil {
		if *request.ActiveRooms < 0 {
			return nil, fmt.Errorf("%w: activeRooms must be non-negative", ErrInvalidArgument)
		}
		value := *request.ActiveRooms
		wireRequest.ActiveRooms = &value
	}

	var wire heartbeatResponseWire
	spec := requestSpec{
		op:      "heartbeat",
		path:    serversPathPrefix + serverID + heartbeatPathSuffix,
		token:   hostToken,
		body:    wireRequest,
		secrets: []string{hostToken},
	}
	if err := c.doJSON(ctx, spec, &wire); err != nil {
		return nil, err
	}

	if wire.ServerID != serverID {
		return nil, &ProtocolError{Op: "heartbeat", Reason: "response serverId does not match the requested server"}
	}
	if wire.Status != "online" {
		return nil, &ProtocolError{Op: "heartbeat", Reason: `response status is not "online"`}
	}
	if wire.NextHeartbeatSeconds < 0 {
		return nil, &ProtocolError{Op: "heartbeat", Reason: "nextHeartbeatSeconds must not be negative"}
	}
	serverTimeOut, err := parseRFC3339UTC(wire.ServerTime)
	if err != nil {
		return nil, &ProtocolError{Op: "heartbeat", Reason: "serverTime is not an RFC3339 UTC timestamp"}
	}
	return &HeartbeatResult{
		ServerID:             wire.ServerID,
		Status:               wire.Status,
		NextHeartbeatSeconds: wire.NextHeartbeatSeconds,
		ServerTime:           serverTimeOut,
	}, nil
}

// doJSON issues one POST request, maps non-200 responses to *APIError, and
// decodes a 200 body into out. Transport and decoding failures are sanitized
// so neither the bearer token nor raw response bodies leak into errors.
func (c *Client) doJSON(ctx context.Context, spec requestSpec, out any) error {
	var bodyReader io.Reader
	if spec.body != nil {
		encoded, err := json.Marshal(spec.body)
		if err != nil {
			return fmt.Errorf("controlplane: encode %s request: %w", spec.op, err)
		}
		bodyReader = bytes.NewReader(encoded)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL.String()+spec.path, bodyReader)
	if err != nil {
		return &TransportError{Op: spec.op, message: "could not build request", cause: err}
	}
	req.Header.Set("Accept", "application/json")
	if spec.body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	req.Header.Set("Authorization", "Bearer "+spec.token)
	req.Header.Set("X-Protocol-Version", strconv.Itoa(ProtocolVersion))
	req.Header.Set("User-Agent", clientUserAgent)
	if spec.idempotencyKey != "" {
		req.Header.Set("Idempotency-Key", spec.idempotencyKey)
	}
	// X-Request-Id is optional for the server; include a UUIDv7 when randomness
	// is available so server logs and errors can be correlated with host logs.
	if requestID, err := generateUUIDv7(c.now(), c.rand); err == nil {
		req.Header.Set("X-Request-Id", requestID)
	}

	started := time.Now()
	resp, err := c.hc.Do(req)
	if err != nil {
		return &TransportError{
			Op:      spec.op,
			message: sanitizeText(err.Error(), maxReasonLength, spec.secrets...),
			cause:   err,
		}
	}
	defer resp.Body.Close()

	if c.logger != nil {
		c.logger.Debug("control-plane request completed",
			"op", spec.op,
			"method", http.MethodPost,
			"path", spec.path,
			"status", resp.StatusCode,
			"durationMs", time.Since(started).Milliseconds(),
		)
	}

	respBody, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBodyBytes+1))
	if err != nil {
		return &TransportError{
			Op:      spec.op,
			message: sanitizeText(err.Error(), maxReasonLength, spec.secrets...),
			cause:   err,
		}
	}
	if len(respBody) > maxResponseBodyBytes {
		return &ProtocolError{Op: spec.op, Reason: fmt.Sprintf("response body exceeds %d bytes", maxResponseBodyBytes)}
	}
	if resp.StatusCode != http.StatusOK {
		return parseAPIError(resp, respBody, spec.secrets...)
	}
	// Unknown response fields are ignored on purpose: contract §1.3 requires
	// clients to tolerate additive fields.
	if err := json.Unmarshal(respBody, out); err != nil {
		return &ProtocolError{Op: spec.op, Reason: "response body is not valid JSON for the v1 contract"}
	}
	return nil
}

// isValidTokenValue reports whether token can be sent as an opaque bearer token
// value: non-empty, bounded, and limited to the worker's bearer grammar.
func isValidTokenValue(token string) bool {
	return token != "" && len(token) <= maxTokenValueLength && bearerValueRe.MatchString(token)
}

func validateBearerTokenValue(name, token string) error {
	if isValidTokenValue(token) {
		return nil
	}
	if token == "" {
		return fmt.Errorf("%w: %s is required", ErrInvalidArgument, name)
	}
	return fmt.Errorf("%w: %s has an invalid format", ErrInvalidArgument, name)
}

func normalizeLiveKitURL(raw string) (string, error) {
	value := strings.TrimSpace(raw)
	if value == "" {
		return "", fmt.Errorf("%w: livekitUrl is required", ErrInvalidArgument)
	}
	if len(value) > 512 || !wssURLRe.MatchString(value) {
		return "", fmt.Errorf("%w: livekitUrl must be a wss:// URL without whitespace", ErrInvalidArgument)
	}
	return value, nil
}

func isLiveKitURL(value string) bool {
	return len(value) <= 512 && wssURLRe.MatchString(value)
}

func normalizePublicHost(raw string) (string, error) {
	host := strings.TrimSpace(raw)
	if host == "" {
		return "", nil
	}
	if len(host) > maxPublicHostLength {
		return "", fmt.Errorf("%w: publicHost must be at most %d characters", ErrInvalidArgument, maxPublicHostLength)
	}
	for _, r := range host {
		if r < 0x20 || r == 0x7f {
			return "", fmt.Errorf("%w: publicHost contains control characters", ErrInvalidArgument)
		}
	}
	return host, nil
}

// parseRFC3339UTC parses a strictly RFC3339 UTC timestamp ending in "Z".
func parseRFC3339UTC(value string) (time.Time, error) {
	if !rfc3339UTCRe.MatchString(value) {
		return time.Time{}, errors.New("timestamp is not RFC3339 UTC ending with Z")
	}
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		return time.Time{}, err
	}
	return parsed.UTC(), nil
}
