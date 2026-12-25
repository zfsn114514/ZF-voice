package controlplane

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Client-synthesised error codes that are not part of the server error-code
// table (docs/contracts/error-codes.json).
const (
	// CodeRedirectNotAllowed marks a 3xx response; the client never follows
	// redirects so bearer credentials cannot be forwarded to another location.
	CodeRedirectNotAllowed = "redirect_not_allowed"
	// CodeUnknown is used when an error response carries no parseable contract
	// error envelope.
	CodeUnknown = "unknown_error"
)

// Sentinel errors returned by this package. Use errors.Is to match them.
var (
	// ErrInsecureBaseURL reports a non-HTTPS control-plane base URL. Plain http
	// is only accepted for explicit loopback tests (ClientOptions.AllowInsecureLoopback).
	ErrInsecureBaseURL = errors.New("controlplane: base URL must use https")
	// ErrInvalidArgument reports client-side argument validation failures; such
	// errors are never retried by Manager.
	ErrInvalidArgument = errors.New("controlplane: invalid argument")
	// ErrAlreadyRunning is returned by a second concurrent (*Manager).Run call.
	ErrAlreadyRunning = errors.New("controlplane: manager is already running")
)

// APIError is returned when the control plane answers with a non-200 HTTP
// response. Use errors.As to obtain it:
//
//	var apiErr *controlplane.APIError
//	if errors.As(err, &apiErr) { ... apiErr.Status, apiErr.Code ... }
//
// Message is scrubbed of the bearer token in use, reduced to a single line and
// truncated to 512 bytes. APIError never stores the host or enrollment token.
type APIError struct {
	// Status is the HTTP status code of the response (3xx included, since
	// redirects are surfaced rather than followed).
	Status int
	// Code is the contract error code from the error envelope, or
	// CodeRedirectNotAllowed / CodeUnknown when no envelope is available.
	Code string
	// Message is the redacted, single-line human-readable error text.
	Message string
	// RequestID is the requestId from the error envelope, falling back to the
	// X-Request-Id response header.
	RequestID string
	// RetryAfter is the parsed Retry-After duration, when the response carried
	// a positive integer-seconds header (typically 429).
	RetryAfter time.Duration
}

// Error implements error. The message is already scrubbed and single-line.
func (e *APIError) Error() string {
	code := e.Code
	if code == "" {
		code = CodeUnknown
	}
	msg := e.Message
	if msg == "" {
		msg = http.StatusText(e.Status)
	}
	if e.RequestID != "" {
		return fmt.Sprintf("controlplane: HTTP %d %s: %s (requestId %s)", e.Status, code, msg, e.RequestID)
	}
	return fmt.Sprintf("controlplane: HTTP %d %s: %s", e.Status, code, msg)
}

// Retryable reports whether the response status is transient: 408, 429 or any
// 5xx. Every other status (including 3xx and 4xx such as 401/403/404/409/410)
// is treated as permanent for the current request.
func (e *APIError) Retryable() bool {
	switch {
	case e.Status == http.StatusRequestTimeout, e.Status == http.StatusTooManyRequests:
		return true
	case e.Status >= 500:
		return true
	default:
		return false
	}
}

// TransportError wraps a network-level failure (DNS, connect, TLS, timeout,
// context cancellation while reading). Its message is scrubbed and never
// contains credentials. Unwrap exposes the cause so errors.Is(err,
// context.Canceled) and errors.Is(err, context.DeadlineExceeded) work.
type TransportError struct {
	Op      string
	message string
	cause   error
}

// Error implements error.
func (e *TransportError) Error() string {
	return "controlplane: " + e.Op + " transport error: " + e.message
}

// Unwrap returns the underlying transport error.
func (e *TransportError) Unwrap() error { return e.cause }

// ProtocolError reports a 200 response that does not satisfy the v1 contract
// (invalid JSON, missing/mismatched required fields, oversized body). The raw
// response body is never included. Protocol errors are treated as retryable by
// Manager (bounded for enrollment, backoff for heartbeats).
type ProtocolError struct {
	Op     string
	Reason string
}

// Error implements error.
func (e *ProtocolError) Error() string {
	return "controlplane: " + e.Op + " response invalid: " + e.Reason
}

// errorEnvelopeWire mirrors docs/contracts/schemas/error.json.
type errorEnvelopeWire struct {
	Error *struct {
		Code      string `json:"code"`
		Message   string `json:"message"`
		RequestID string `json:"requestId"`
	} `json:"error"`
}

// parseAPIError converts a non-200 response into a sanitized *APIError.
func parseAPIError(resp *http.Response, body []byte, secrets ...string) *APIError {
	apiErr := &APIError{
		Status:    resp.StatusCode,
		Code:      CodeUnknown,
		RequestID: strings.TrimSpace(resp.Header.Get("X-Request-Id")),
	}
	if resp.StatusCode >= 300 && resp.StatusCode < 400 {
		apiErr.Code = CodeRedirectNotAllowed
		apiErr.Message = "control plane returned a redirect; redirects are not followed"
		return apiErr
	}
	if d := parseRetryAfter(resp.Header.Get("Retry-After")); d > 0 {
		apiErr.RetryAfter = d
	}
	var envelope errorEnvelopeWire
	if len(body) > 0 && json.Unmarshal(body, &envelope) == nil && envelope.Error != nil {
		if code := strings.TrimSpace(envelope.Error.Code); code != "" {
			apiErr.Code = code
		}
		if msg := strings.TrimSpace(envelope.Error.Message); msg != "" {
			apiErr.Message = msg
		}
		if requestID := strings.TrimSpace(envelope.Error.RequestID); requestID != "" {
			apiErr.RequestID = requestID
		}
	}
	if apiErr.Message == "" {
		apiErr.Message = fmt.Sprintf("control plane returned HTTP %d", resp.StatusCode)
	}
	apiErr.Code = sanitizeText(apiErr.Code, 64, secrets...)
	if apiErr.Code == "" {
		apiErr.Code = CodeUnknown
	}
	apiErr.Message = sanitizeText(apiErr.Message, maxReasonLength, secrets...)
	if apiErr.Message == "" {
		apiErr.Message = "control plane request failed"
	}
	apiErr.RequestID = sanitizeText(apiErr.RequestID, 128, secrets...)
	return apiErr
}

// parseRetryAfter parses an integer-seconds Retry-After header, capping it at
// 24 hours to keep a hostile header from stalling the manager indefinitely.
func parseRetryAfter(value string) time.Duration {
	value = strings.TrimSpace(value)
	if value == "" {
		return 0
	}
	seconds, err := strconv.Atoi(value)
	if err != nil || seconds <= 0 {
		return 0
	}
	if seconds > 86400 {
		seconds = 86400
	}
	return time.Duration(seconds) * time.Second
}

// isPermanentError reports whether err should stop a retry loop instead of
// being retried with backoff. API errors are permanent unless 408/429/5xx;
// argument validation errors are permanent; transport and protocol errors are
// transient. Context cancellation is handled by callers before classification.
func isPermanentError(err error) bool {
	if err == nil {
		return false
	}
	var apiErr *APIError
	if errors.As(err, &apiErr) {
		return !apiErr.Retryable()
	}
	if errors.Is(err, ErrInvalidArgument) {
		return true
	}
	return false
}
