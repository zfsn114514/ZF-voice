package hostdata

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"reflect"
	"regexp"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/zfsn114514/ZF-voice/server/internal/bandwidth"
	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

const (
	protocolVersion             = "1"
	defaultMaxRequestBytes      = 64 * 1024
	defaultTokenClockSkew       = 30 * time.Second
	defaultIdempotencyTTL       = 24 * time.Hour
	defaultMaxIdempotency       = 4096
	maxErrorMessageLength       = 512
	maxErrorDetailKeyLength     = 64
	maxErrorDetailValueLength   = 256
	contentTypeJSON             = "application/json; charset=utf-8"
	headerProtocolVersion       = "X-Protocol-Version"
	headerRequestID             = "X-Request-Id"
	headerIdempotencyKey        = "Idempotency-Key"
	headerChunkSHA256           = "X-Chunk-Sha256"
	headerIdempotencyReplayed   = "Idempotency-Replayed"
	urlPathUploads              = "uploads"
	urlPathAttachments          = "attachments"
	urlPathChunks               = "chunks"
	urlPathComplete             = "complete"
	idempotencyScopeCreate      = "create-upload-session"
	idempotencyScopeComplete    = "complete-upload-session"
	maxUploadTokenTTLSeconds    = 900
	internalErrorMessage        = "Internal server error"
	genericForbiddenMessage     = "You do not have permission to perform this action"
	genericNotFoundMessage      = "Resource not found"
	genericMethodNotAllowedMsg  = "Method not allowed"
	genericUnauthorizedMessage  = "Authentication required"
	genericMalformedAuthMessage = "Malformed Authorization header"
	genericIdempotencyConflict  = "Idempotency-Key was reused with a different request payload"
	genericRequestValidationMsg = "Request validation failed"
	genericPayloadTooLargeMsg   = "Request body exceeds the allowed size"
	genericBadRequestMsg        = "Bad request"
	genericUnsupportedVersion   = "Unsupported protocol version"
	uploadNotConfiguredMessage  = "Upload authorization is not configured"
)

var (
	sha256HexPattern = regexp.MustCompile(`^[0-9a-f]{64}$`)
	// mimeTypePattern mirrors docs/contracts/schemas/common.json#/$defs/mimeType.
	mimeTypePattern = regexp.MustCompile(`^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$`)
	// chunkIndexPattern accepts "0" or a non-zero unsigned decimal without
	// leading zeros, matching the Worker's parsePathInteger helper.
	chunkIndexPattern = regexp.MustCompile(`^(0|[1-9][0-9]{0,9})$`)
)

// Config configures the host data-plane HTTP handler.
type Config struct {
	// Engine is the file transfer engine backing the handlers. Required.
	Engine *filetransfer.Engine
	// ServerID is the owner server this host is bound to. Upload tokens whose
	// serverId does not equal this UUIDv7 are rejected with 403 forbidden.
	ServerID string
	// UploadTokenSecret is the HMAC-SHA256 key shared with the control plane
	// (Worker env UPLOAD_TOKEN_SECRET). When empty every upload endpoint fails
	// closed with 503 service_unavailable.
	UploadTokenSecret string
	// Clock returns the current time; nil uses time.Now. It drives token
	// expiry, request id generation and the default idempotency cache.
	Clock func() time.Time
	// AttachmentPolicy authorizes GET/DELETE /v1/host/attachments/{id}. When
	// nil the attachment routes fail closed with 403 forbidden. It does not
	// affect upload endpoints.
	AttachmentPolicy AttachmentPolicy
	// Idempotency overrides the idempotency cache used by create and complete.
	// When nil a cache is created from IdempotencyTTL, MaxIdempotencyEntries,
	// Clock and (when set) IdempotencyDir.
	Idempotency *IdempotencyCache
	// IdempotencyDir, when non-empty and Idempotency is nil, backs the default
	// idempotency cache with on-disk records in that directory (created with
	// 0700 permissions) so completed create/complete responses replay after a
	// host restart. When empty the default cache is process-local only.
	IdempotencyDir string
	// MaxRequestBytes bounds JSON request bodies (default 64 KiB). Larger
	// bodies return 413 payload_too_large both from Content-Length and while
	// streaming.
	MaxRequestBytes int64
	// SessionTTL is passed as CreateRequest.TTL. Zero uses the engine default
	// (24 hours).
	SessionTTL time.Duration
	// IdempotencyTTL is the lifetime of a cached idempotent response when
	// Idempotency is nil (default 24 hours). It also bounds how long a
	// persisted record created by this process remains replayable.
	IdempotencyTTL time.Duration
	// MaxIdempotencyEntries bounds the default cache when Idempotency is nil
	// (default 4096).
	MaxIdempotencyEntries int
	// TokenClockSkew is the allowed clock skew for a token's iat claim (zero
	// uses a 30 second default). exp is always enforced strictly.
	TokenClockSkew time.Duration
	// UploadBytesPerSecond caps the aggregate chunk-upload throughput of this
	// host shared by all concurrent chunk PUT requests. Zero (the default)
	// disables shaping. Negative values are rejected by NewHandler.
	UploadBytesPerSecond int64
	// DownloadBytesPerSecond caps the aggregate attachment-download throughput
	// shared by all concurrent attachment GET responses. Zero (the default)
	// disables shaping. Negative values are rejected by NewHandler.
	DownloadBytesPerSecond int64
	// BandwidthWait overrides how the bandwidth limiter sleeps while a stream
	// waits for tokens. It exists for deterministic tests; nil uses a
	// context-aware timer. It never affects requests that are not throttled.
	BandwidthWait func(ctx context.Context, d time.Duration) error
	// Request-level rate limits, in requests per minute, for the upload and
	// download directions. Each direction has three independent fixed
	// one-minute buckets: server, channel and user. Zero (the default) disables
	// that dimension; negative values are rejected by NewHandler. This is
	// independent from the byte-rate bandwidth shaping above: exceeding
	// bandwidth waits (backpressure) while exceeding request rates returns 429
	// rate_limited.
	UploadServerRequestsPerMinute    int64
	UploadChannelRequestsPerMinute   int64
	UploadUserRequestsPerMinute      int64
	DownloadServerRequestsPerMinute  int64
	DownloadChannelRequestsPerMinute int64
	DownloadUserRequestsPerMinute    int64
}

// NewHandler builds the host data-plane handler. It never opens a listener.
func NewHandler(cfg Config) (http.Handler, error) {
	if cfg.Engine == nil {
		return nil, errors.New("hostdata: Engine is required")
	}
	if cfg.ServerID == "" {
		return nil, errors.New("hostdata: ServerID is required")
	}
	if !filetransfer.IsUUIDv7(cfg.ServerID) {
		return nil, errors.New("hostdata: ServerID must be a UUIDv7")
	}
	if cfg.SessionTTL < 0 {
		return nil, errors.New("hostdata: SessionTTL must not be negative")
	}
	if cfg.UploadBytesPerSecond < 0 || cfg.DownloadBytesPerSecond < 0 {
		return nil, errors.New("hostdata: bandwidth limits must not be negative")
	}
	if cfg.UploadServerRequestsPerMinute < 0 || cfg.UploadChannelRequestsPerMinute < 0 || cfg.UploadUserRequestsPerMinute < 0 ||
		cfg.DownloadServerRequestsPerMinute < 0 || cfg.DownloadChannelRequestsPerMinute < 0 || cfg.DownloadUserRequestsPerMinute < 0 {
		return nil, errors.New("hostdata: request rate limits must not be negative")
	}
	clock := cfg.Clock
	if clock == nil {
		clock = time.Now
	}
	uploadRateLimits, err := newDirectionRateLimits(clock,
		cfg.UploadServerRequestsPerMinute, cfg.UploadChannelRequestsPerMinute, cfg.UploadUserRequestsPerMinute)
	if err != nil {
		return nil, fmt.Errorf("hostdata: upload rate limits: %w", err)
	}
	downloadRateLimits, err := newDirectionRateLimits(clock,
		cfg.DownloadServerRequestsPerMinute, cfg.DownloadChannelRequestsPerMinute, cfg.DownloadUserRequestsPerMinute)
	if err != nil {
		return nil, fmt.Errorf("hostdata: download rate limits: %w", err)
	}
	uploadBandwidth, err := bandwidth.NewLimiter(bandwidth.Config{
		BytesPerSecond: cfg.UploadBytesPerSecond,
		Now:            clock,
		Sleep:          cfg.BandwidthWait,
	})
	if err != nil {
		return nil, fmt.Errorf("hostdata: upload bandwidth: %w", err)
	}
	downloadBandwidth, err := bandwidth.NewLimiter(bandwidth.Config{
		BytesPerSecond: cfg.DownloadBytesPerSecond,
		Now:            clock,
		Sleep:          cfg.BandwidthWait,
	})
	if err != nil {
		return nil, fmt.Errorf("hostdata: download bandwidth: %w", err)
	}
	maxRequest := cfg.MaxRequestBytes
	if maxRequest <= 0 {
		maxRequest = defaultMaxRequestBytes
	}
	skew := cfg.TokenClockSkew
	if skew <= 0 {
		skew = defaultTokenClockSkew
	}
	idemTTL := cfg.IdempotencyTTL
	if idemTTL <= 0 {
		idemTTL = defaultIdempotencyTTL
	}
	maxIdem := cfg.MaxIdempotencyEntries
	if maxIdem <= 0 {
		maxIdem = defaultMaxIdempotency
	}
	idem := cfg.Idempotency
	if idem == nil || idem.entries == nil {
		if cfg.IdempotencyDir != "" {
			persistent, err := OpenPersistentIdempotencyCache(PersistentIdempotencyConfig{
				Dir:        cfg.IdempotencyDir,
				TTL:        idemTTL,
				MaxEntries: maxIdem,
				Clock:      clock,
			})
			if err != nil {
				return nil, fmt.Errorf("hostdata: persistent idempotency: %w", err)
			}
			idem = persistent
		} else {
			idem = newIdempotencyCache(idemTTL, maxIdem, clock)
		}
	}
	return &handler{
		engine:             cfg.Engine,
		serverID:           cfg.ServerID,
		secret:             cfg.UploadTokenSecret,
		clock:              clock,
		policy:             cfg.AttachmentPolicy,
		idem:               idem,
		maxRequestBytes:    maxRequest,
		sessionTTL:         cfg.SessionTTL,
		tokenClockSkew:     skew,
		uploadBandwidth:    uploadBandwidth,
		downloadBandwidth:  downloadBandwidth,
		uploadRateLimits:   uploadRateLimits,
		downloadRateLimits: downloadRateLimits,
	}, nil
}

type handler struct {
	engine             *filetransfer.Engine
	serverID           string
	secret             string
	clock              func() time.Time
	policy             AttachmentPolicy
	idem               *IdempotencyCache
	maxRequestBytes    int64
	sessionTTL         time.Duration
	tokenClockSkew     time.Duration
	uploadBandwidth    *bandwidth.Limiter
	downloadBandwidth  *bandwidth.Limiter
	uploadRateLimits   directionRateLimits
	downloadRateLimits directionRateLimits
}

func (h *handler) now() time.Time { return h.clock().UTC() }

// ServeHTTP routes requests and writes contract-shaped errors for unknown
// routes, unsupported methods and unsupported protocol versions.
func (h *handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	reqID := h.requestID(r)
	hdr := w.Header()
	hdr.Set(headerProtocolVersion, protocolVersion)
	hdr.Set(headerRequestID, reqID)
	hdr.Set("Cache-Control", "no-store")
	hdr.Set("X-Content-Type-Options", "nosniff")
	hdr.Set("Referrer-Policy", "no-referrer")
	// Every data-plane response carries X-RateLimit-* (contract §1.10).
	// Routes that authenticate and pass the limiter overwrite these sentinel
	// values with the effective bucket; responses that never reach a bucket
	// keep 0/0/0 and never set Retry-After.
	setUnratedHeaders(hdr)

	if herr := checkProtocolVersion(r); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}

	parts, ok := splitPath(r.URL)
	if !ok {
		writeHTTPError(w, reqID, &httpError{Code: "not_found", Message: genericNotFoundMessage})
		return
	}
	switch {
	case len(parts) == 3 && parts[0] == "v1" && parts[1] == "host" && parts[2] == urlPathUploads:
		if r.Method != http.MethodPost {
			writeMethodNotAllowed(w, reqID, http.MethodPost)
			return
		}
		h.handleCreateUploadSession(w, r, reqID)

	case len(parts) == 4 && parts[0] == "v1" && parts[1] == "host" && parts[2] == urlPathUploads:
		switch r.Method {
		case http.MethodGet:
			h.handleGetUploadSession(w, r, reqID, parts[3])
		case http.MethodDelete:
			h.handleAbortUploadSession(w, r, reqID, parts[3])
		default:
			writeMethodNotAllowed(w, reqID, "GET, DELETE")
		}

	case len(parts) == 6 && parts[0] == "v1" && parts[1] == "host" && parts[2] == urlPathUploads && parts[4] == urlPathChunks:
		if r.Method != http.MethodPut {
			writeMethodNotAllowed(w, reqID, http.MethodPut)
			return
		}
		h.handleWriteChunk(w, r, reqID, parts[3], parts[5])

	case len(parts) == 5 && parts[0] == "v1" && parts[1] == "host" && parts[2] == urlPathUploads && parts[4] == urlPathComplete:
		if r.Method != http.MethodPost {
			writeMethodNotAllowed(w, reqID, http.MethodPost)
			return
		}
		h.handleCompleteUpload(w, r, reqID, parts[3])

	case len(parts) == 4 && parts[0] == "v1" && parts[1] == "host" && parts[2] == urlPathAttachments:
		switch r.Method {
		case http.MethodGet:
			h.handleDownloadAttachment(w, r, reqID, parts[3])
		case http.MethodDelete:
			h.handleDeleteAttachment(w, r, reqID, parts[3])
		default:
			writeMethodNotAllowed(w, reqID, "GET, DELETE")
		}

	default:
		writeHTTPError(w, reqID, &httpError{Code: "not_found", Message: genericNotFoundMessage})
	}
}

func writeMethodNotAllowed(w http.ResponseWriter, reqID, allow string) {
	w.Header().Set("Allow", allow)
	writeHTTPError(w, reqID, &httpError{Code: "method_not_allowed", Message: genericMethodNotAllowedMsg})
}

// splitPath splits the escaped URL path into unescaped segments. It rejects
// empty segments (including trailing slashes), unescaping failures and any
// segment that decodes to a path separator, backslash or NUL so encoded
// traversal can never be interpreted as a route or resource identifier.
func splitPath(u *url.URL) ([]string, bool) {
	if u == nil {
		return nil, false
	}
	escaped := u.EscapedPath()
	if escaped == "" || escaped[0] != '/' {
		return nil, false
	}
	raw := strings.Split(escaped[1:], "/")
	if len(raw) == 0 {
		return nil, false
	}
	parts := make([]string, len(raw))
	for i, seg := range raw {
		if seg == "" {
			return nil, false
		}
		decoded, err := url.PathUnescape(seg)
		if err != nil || strings.ContainsAny(decoded, "/\\\x00") {
			return nil, false
		}
		parts[i] = decoded
	}
	return parts, true
}

func checkProtocolVersion(r *http.Request) *httpError {
	values := r.Header.Values(headerProtocolVersion)
	if len(values) == 0 {
		return nil
	}
	if len(values) != 1 || strings.TrimSpace(values[0]) != protocolVersion {
		return &httpError{Code: "unsupported_version", Message: genericUnsupportedVersion}
	}
	return nil
}

func (h *handler) requestID(r *http.Request) string {
	values := r.Header.Values(headerRequestID)
	if len(values) == 1 && filetransfer.IsUUIDv7(values[0]) {
		return values[0]
	}
	id, err := newUUIDv7(h.clock())
	if err != nil {
		return fallbackUUIDv7(h.clock())
	}
	return id
}

var uuidFallbackCounter atomic.Uint64

func newUUIDv7(t time.Time) (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[6:]); err != nil {
		return "", err
	}
	ms := t.UTC().UnixMilli()
	b[0] = byte(ms >> 40)
	b[1] = byte(ms >> 32)
	b[2] = byte(ms >> 24)
	b[3] = byte(ms >> 16)
	b[4] = byte(ms >> 8)
	b[5] = byte(ms)
	b[6] = (b[6] & 0x0f) | 0x70
	b[8] = (b[8] & 0x3f) | 0x80
	return formatUUID(b), nil
}

func fallbackUUIDv7(t time.Time) string {
	sum := sha256.Sum256([]byte(fmt.Sprintf("%d:%d", t.UTC().UnixNano(), uuidFallbackCounter.Add(1))))
	var b [16]byte
	copy(b[:], sum[:16])
	ms := t.UTC().UnixMilli()
	b[0] = byte(ms >> 40)
	b[1] = byte(ms >> 32)
	b[2] = byte(ms >> 24)
	b[3] = byte(ms >> 16)
	b[4] = byte(ms >> 8)
	b[5] = byte(ms)
	b[6] = (b[6] & 0x0f) | 0x70
	b[8] = (b[8] & 0x3f) | 0x80
	return formatUUID(b)
}

func formatUUID(b [16]byte) string {
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// httpError is an internal representation of a canonical error envelope.
type httpError struct {
	Code    string
	Message string
	Details map[string]string
}

func (e *httpError) Error() string {
	if e == nil {
		return ""
	}
	return e.Code
}

func internalError() *httpError {
	return &httpError{Code: "internal_error", Message: internalErrorMessage}
}

func validationError(field, reason string) *httpError {
	return &httpError{
		Code:    "validation_error",
		Message: genericRequestValidationMsg,
		Details: map[string]string{"field": field, "reason": reason},
	}
}

func badRequest(message, field string) *httpError {
	e := &httpError{Code: "bad_request", Message: message}
	if field != "" {
		e.Details = map[string]string{"field": field}
	}
	return e
}

func forbiddenError() *httpError {
	return &httpError{Code: "forbidden", Message: genericForbiddenMessage}
}

// errorStatuses mirrors control-plane/worker/src/http/errors.js ERROR_STATUS
// and docs/contracts/error-codes.json.
var errorStatuses = map[string]int{
	"bad_request":            http.StatusBadRequest,
	"validation_error":       http.StatusBadRequest,
	"unsupported_version":    http.StatusUpgradeRequired,
	"unauthorized":           http.StatusUnauthorized,
	"forbidden":              http.StatusForbidden,
	"not_found":              http.StatusNotFound,
	"method_not_allowed":     http.StatusMethodNotAllowed,
	"conflict":               http.StatusConflict,
	"idempotency_conflict":   http.StatusConflict,
	"precondition_failed":    http.StatusPreconditionFailed,
	"payload_too_large":      http.StatusRequestEntityTooLarge,
	"quota_exceeded":         http.StatusRequestEntityTooLarge,
	"unsupported_media_type": http.StatusUnsupportedMediaType,
	"range_not_satisfiable":  http.StatusRequestedRangeNotSatisfiable,
	"expired":                http.StatusUnauthorized,
	"replay_rejected":        http.StatusConflict,
	"request_timeout":        http.StatusRequestTimeout,
	"rate_limited":           http.StatusTooManyRequests,
	"unknown_action":         http.StatusBadRequest,
	"handler_error":          http.StatusInternalServerError,
	"internal_error":         http.StatusInternalServerError,
	"service_unavailable":    http.StatusServiceUnavailable,
	"gateway_timeout":        http.StatusGatewayTimeout,
}

var defaultErrorMessages = map[string]string{
	"bad_request":            genericBadRequestMsg,
	"validation_error":       genericRequestValidationMsg,
	"unsupported_version":    genericUnsupportedVersion,
	"unauthorized":           genericUnauthorizedMessage,
	"forbidden":              genericForbiddenMessage,
	"not_found":              genericNotFoundMessage,
	"method_not_allowed":     genericMethodNotAllowedMsg,
	"conflict":               "Resource state conflict",
	"idempotency_conflict":   genericIdempotencyConflict,
	"precondition_failed":    "Precondition failed",
	"payload_too_large":      "Payload exceeds the allowed limit",
	"quota_exceeded":         "Storage quota exceeded",
	"unsupported_media_type": "Unsupported media type",
	"range_not_satisfiable":  "Requested byte range is not satisfiable",
	"expired":                "Resource has expired",
	"replay_rejected":        "Request replay rejected",
	"request_timeout":        "Request timeout",
	"rate_limited":           "Too many requests",
	"unknown_action":         "Unknown action",
	"handler_error":          internalErrorMessage,
	"internal_error":         internalErrorMessage,
	"service_unavailable":    "Service unavailable",
	"gateway_timeout":        "Gateway timeout",
}

// engineError maps a filetransfer error to a redacted contract error. Unknown
// errors and internal errors never expose the engine message or wrapped cause
// (which may contain filesystem paths).
func engineError(err error) *httpError {
	if err == nil {
		return nil
	}
	code := filetransfer.CodeOf(err)
	if code == "" {
		return internalError()
	}
	if _, known := errorStatuses[code]; !known {
		return internalError()
	}
	if code == "internal_error" || code == "handler_error" {
		return internalError()
	}
	message := ""
	var fe *filetransfer.Error
	if errors.As(err, &fe) && fe != nil {
		message = fe.Message
	}
	if strings.TrimSpace(message) == "" {
		message = defaultErrorMessages[code]
	}
	return &httpError{Code: code, Message: message}
}

type errorEnvelope struct {
	Error errorBody `json:"error"`
}

type errorBody struct {
	Code      string            `json:"code"`
	Message   string            `json:"message"`
	RequestID string            `json:"requestId"`
	Details   map[string]string `json:"details,omitempty"`
}

func writeHTTPError(w http.ResponseWriter, reqID string, herr *httpError) {
	if herr == nil {
		herr = internalError()
	}
	// Error output always carries the contract rate-limit headers, including
	// when writeHTTPError is invoked directly by tests or before a bucket is
	// evaluated. Handlers that already set a real decision keep it.
	if w.Header().Get(headerRateLimitLimit) == "" {
		setUnratedHeaders(w.Header())
	}
	status, known := errorStatuses[herr.Code]
	if !known {
		herr = internalError()
		status = http.StatusInternalServerError
	}
	message := sanitizeMessage(herr.Message)
	if herr.Code == "internal_error" || herr.Code == "handler_error" {
		message = internalErrorMessage
	}
	if message == "" {
		message = defaultErrorMessages[herr.Code]
	}
	payload := errorEnvelope{Error: errorBody{
		Code:      herr.Code,
		Message:   message,
		RequestID: reqID,
		Details:   sanitizeDetails(herr.Details),
	}}
	body, err := json.Marshal(payload)
	if err != nil {
		// errorBody only contains strings and a string map; this is a
		// defensive fallback that still produces a valid contract envelope.
		body = []byte(`{"error":{"code":"internal_error","message":"` + internalErrorMessage + `","requestId":"` + reqID + `"}}`)
		status = http.StatusInternalServerError
	}
	writeJSONBytes(w, status, body)
}

func writeJSONBytes(w http.ResponseWriter, status int, body []byte) {
	w.Header().Set("Content-Type", contentTypeJSON)
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

func writeJSONValue(w http.ResponseWriter, reqID string, status int, value any) {
	body, err := json.Marshal(value)
	if err != nil {
		writeHTTPError(w, reqID, internalError())
		return
	}
	writeJSONBytes(w, status, body)
}

func sanitizeMessage(message string) string {
	text := strings.TrimSpace(message)
	text = strings.ReplaceAll(text, "\r", " ")
	text = strings.ReplaceAll(text, "\n", " ")
	if utf8.RuneCountInString(text) > maxErrorMessageLength {
		runes := []rune(text)
		text = string(runes[:maxErrorMessageLength-1]) + "…"
	}
	return text
}

func sanitizeDetails(details map[string]string) map[string]string {
	if len(details) == 0 {
		return nil
	}
	out := make(map[string]string, len(details))
	for k, v := range details {
		out[truncateDetail(k, maxErrorDetailKeyLength)] = truncateDetail(v, maxErrorDetailValueLength)
	}
	return out
}

func truncateDetail(value string, max int) string {
	value = strings.ReplaceAll(value, "\r", " ")
	value = strings.ReplaceAll(value, "\n", " ")
	if utf8.RuneCountInString(value) > max {
		runes := []rune(value)
		return string(runes[:max]) + "…"
	}
	return value
}

// readLimitedBody reads at most limit bytes. It checks Content-Length for an
// early rejection but never trusts it: the stream itself is bounded with
// http.MaxBytesReader.
func readLimitedBody(w http.ResponseWriter, r *http.Request, limit int64) ([]byte, *httpError) {
	if r.ContentLength > limit {
		return nil, &httpError{Code: "payload_too_large", Message: genericPayloadTooLargeMsg}
	}
	if r.Body == nil {
		return nil, nil
	}
	limited := http.MaxBytesReader(w, r.Body, limit)
	data, err := io.ReadAll(limited)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return nil, &httpError{Code: "payload_too_large", Message: genericPayloadTooLargeMsg}
		}
		return nil, badRequest("Request body could not be read", "")
	}
	return data, nil
}

// decodeJSONObject strictly decodes a JSON object into dst using
// DisallowUnknownFields and contract-style validation errors. An empty body is
// treated as an empty object so required-field validation reports the missing
// fields (matching the Worker's readJsonBody behavior).
func decodeJSONObject(raw []byte, dst any) *httpError {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		trimmed = []byte("{}")
	}
	if !json.Valid(trimmed) {
		return badRequest("Request body is not valid JSON", "")
	}
	if trimmed[0] != '{' {
		return validationError("body", "must be a JSON object")
	}
	dec := json.NewDecoder(bytes.NewReader(trimmed))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return jsonDecodeError(err)
	}
	if err := dec.Decode(new(any)); err != io.EOF {
		return badRequest("Request body is not valid JSON", "")
	}
	return nil
}

func jsonDecodeError(err error) *httpError {
	var typeErr *json.UnmarshalTypeError
	if errors.As(err, &typeErr) {
		field := "body"
		if typeErr.Field != "" {
			field = "body." + typeErr.Field
		}
		reason := "has an invalid type"
		switch typeErr.Type.Kind() {
		case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64:
			reason = "must be an integer"
		case reflect.String:
			reason = "must be a string"
		case reflect.Bool:
			reason = "must be a boolean"
		case reflect.Slice, reflect.Array:
			reason = "must be an array"
		}
		return validationError(field, reason)
	}
	const unknownPrefix = "json: unknown field "
	message := err.Error()
	if strings.HasPrefix(message, unknownPrefix) {
		name := strings.Trim(message[len(unknownPrefix):], `"`)
		return validationError("body."+name, "is not a known field")
	}
	return badRequest("Request body is not valid JSON", "")
}

func validatePathUUID(value, field string) *httpError {
	if !filetransfer.IsUUIDv7(value) {
		return validationError(field, "must be a lowercase UUIDv7 string")
	}
	return nil
}

func requireIdempotencyKey(r *http.Request) (string, *httpError) {
	values := r.Header.Values(headerIdempotencyKey)
	if len(values) == 0 || (len(values) == 1 && strings.TrimSpace(values[0]) == "") {
		return "", badRequest("Idempotency-Key header is required", "header.Idempotency-Key")
	}
	if len(values) != 1 {
		return "", badRequest("Idempotency-Key header must be a single value", "header.Idempotency-Key")
	}
	if !filetransfer.IsUUIDv7(values[0]) {
		return "", badRequest("Idempotency-Key header must be a UUIDv7", "header.Idempotency-Key")
	}
	return values[0], nil
}
