package filetransfer

import "errors"

// Canonical ZFVoice API contract error codes used by the host file data plane
// (see docs/contracts/error-codes.json). Handlers map Error.Code directly to
// the JSON error envelope; the engine itself never opens a listener.
const (
	CodeValidationError      = "validation_error"
	CodeForbidden            = "forbidden"
	CodeNotFound             = "not_found"
	CodeConflict             = "conflict"
	CodePayloadTooLarge      = "payload_too_large"
	CodePreconditionFailed   = "precondition_failed"
	CodeExpired              = "expired"
	CodeRangeNotSatisfiable  = "range_not_satisfiable"
	CodeQuotaExceeded        = "quota_exceeded"
	CodeUnsupportedMediaType = "unsupported_media_type"
	CodeInternalError        = "internal_error"
)

// Error is a structured file transfer error carrying a canonical contract error
// code. Message is always a fixed, sanitized string; the wrapped cause (which
// may contain disk paths or validator details) is only reachable through
// Unwrap for server-side logging and must never be written to clients.
type Error struct {
	Code    string
	Message string
	cause   error
}

// Error implements the error interface with a sanitized message.
func (e *Error) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Message == "" {
		return e.Code
	}
	return e.Code + ": " + e.Message
}

// Unwrap exposes the internal cause for logging and errors.Is/errors.As.
func (e *Error) Unwrap() error { return e.cause }

// Is matches errors by canonical contract code so callers can use errors.Is
// with the exported sentinel errors even when a message or cause is attached.
func (e *Error) Is(target error) bool {
	t, ok := target.(*Error)
	if !ok || t == nil || e == nil {
		return false
	}
	return e.Code == t.Code
}

// Sentinel errors for each contract error code. errors.Is(err, ErrX) matches
// any *Error carrying the same Code.
var (
	ErrValidationError      = &Error{Code: CodeValidationError, Message: "request validation failed"}
	ErrForbidden            = &Error{Code: CodeForbidden, Message: "operation is not permitted"}
	ErrNotFound             = &Error{Code: CodeNotFound, Message: "resource not found"}
	ErrConflict             = &Error{Code: CodeConflict, Message: "resource state conflict"}
	ErrPayloadTooLarge      = &Error{Code: CodePayloadTooLarge, Message: "payload exceeds the allowed limit"}
	ErrPreconditionFailed   = &Error{Code: CodePreconditionFailed, Message: "precondition failed"}
	ErrExpired              = &Error{Code: CodeExpired, Message: "resource has expired"}
	ErrRangeNotSatisfiable  = &Error{Code: CodeRangeNotSatisfiable, Message: "requested byte range is not satisfiable"}
	ErrQuotaExceeded        = &Error{Code: CodeQuotaExceeded, Message: "storage quota exceeded"}
	ErrUnsupportedMediaType = &Error{Code: CodeUnsupportedMediaType, Message: "attachment media type is not allowed"}
	ErrInternal             = &Error{Code: CodeInternalError, Message: "internal file transfer error"}
)

func newError(code, message string, cause error) *Error {
	return &Error{Code: code, Message: message, cause: cause}
}

// CodeOf returns the canonical contract error code of err, or "" when err is
// nil or does not wrap a *Error. Callers should map unknown errors to
// internal_error without echoing the original error text.
func CodeOf(err error) string {
	if err == nil {
		return ""
	}
	var fe *Error
	if errors.As(err, &fe) {
		return fe.Code
	}
	return ""
}
