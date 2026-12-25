package ipc

import "fmt"

// Error codes returned by the local management IPC protocol.
const (
	ErrBadRequest         = "bad_request"
	ErrUnsupportedVersion = "unsupported_version"
	ErrUnauthorized       = "unauthorized"
	ErrForbidden          = "forbidden"
	ErrReplay             = "replay_rejected"
	ErrExpired            = "expired"
	ErrRateLimited        = "rate_limited"
	ErrTimeout            = "request_timeout"
	ErrUnknownAction      = "unknown_action"
	ErrHandler            = "handler_error"
)

// Error is a structured protocol error safe to return to authorized clients.
type Error struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *Error) Error() string {
	if e == nil {
		return "<nil>"
	}
	return fmt.Sprintf("%s: %s", e.Code, e.Message)
}

func newError(code, msg string) *Error {
	return &Error{Code: code, Message: msg}
}
