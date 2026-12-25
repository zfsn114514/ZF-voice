package hostdata

import (
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

func writeErrorForTest(t *testing.T, herr *httpError) *httptest.ResponseRecorder {
	t.Helper()
	reqID, err := newUUIDv7(time.Now())
	if err != nil {
		t.Fatalf("newUUIDv7: %v", err)
	}
	rec := httptest.NewRecorder()
	rec.Header().Set("X-Protocol-Version", "1")
	rec.Header().Set("X-Request-Id", reqID)
	rec.Header().Set("Cache-Control", "no-store")
	rec.Header().Set("X-Content-Type-Options", "nosniff")
	writeHTTPError(rec, reqID, herr)
	return rec
}

func TestErrorStatusTableMatchesContract(t *testing.T) {
	want := map[string]int{
		"bad_request":            400,
		"validation_error":       400,
		"unsupported_version":    426,
		"unauthorized":           401,
		"forbidden":              403,
		"not_found":              404,
		"method_not_allowed":     405,
		"conflict":               409,
		"idempotency_conflict":   409,
		"precondition_failed":    412,
		"payload_too_large":      413,
		"quota_exceeded":         413,
		"unsupported_media_type": 415,
		"range_not_satisfiable":  416,
		"expired":                401,
		"replay_rejected":        409,
		"request_timeout":        408,
		"rate_limited":           429,
		"unknown_action":         400,
		"handler_error":          500,
		"internal_error":         500,
		"service_unavailable":    503,
		"gateway_timeout":        504,
	}
	if len(errorStatuses) != len(want) {
		t.Fatalf("errorStatuses has %d codes, want %d", len(errorStatuses), len(want))
	}
	for code, status := range want {
		got, ok := errorStatuses[code]
		if !ok {
			t.Fatalf("missing error code %q", code)
		}
		if got != status {
			t.Fatalf("status[%q] = %d, want %d", code, got, status)
		}
		if defaultErrorMessages[code] == "" {
			t.Fatalf("missing default message for %q", code)
		}
	}
}

func TestEngineErrorMappingAndRedaction(t *testing.T) {
	cases := []struct {
		name        string
		err         error
		wantCode    string
		wantStatus  int
		wantMessage string
	}{
		{"validation", filetransfer.ErrValidationError, "validation_error", 400, filetransfer.ErrValidationError.Message},
		{"forbidden", filetransfer.ErrForbidden, "forbidden", 403, filetransfer.ErrForbidden.Message},
		{"not found", filetransfer.ErrNotFound, "not_found", 404, filetransfer.ErrNotFound.Message},
		{"conflict", filetransfer.ErrConflict, "conflict", 409, filetransfer.ErrConflict.Message},
		{"payload too large", filetransfer.ErrPayloadTooLarge, "payload_too_large", 413, filetransfer.ErrPayloadTooLarge.Message},
		{"precondition", filetransfer.ErrPreconditionFailed, "precondition_failed", 412, filetransfer.ErrPreconditionFailed.Message},
		{"expired", filetransfer.ErrExpired, "expired", 401, filetransfer.ErrExpired.Message},
		{"range", filetransfer.ErrRangeNotSatisfiable, "range_not_satisfiable", 416, filetransfer.ErrRangeNotSatisfiable.Message},
		{"quota", filetransfer.ErrQuotaExceeded, "quota_exceeded", 413, filetransfer.ErrQuotaExceeded.Message},
		{"media type", filetransfer.ErrUnsupportedMediaType, "unsupported_media_type", 415, filetransfer.ErrUnsupportedMediaType.Message},
		{"wrapped conflict", fmt.Errorf("outer: %w", filetransfer.ErrConflict), "conflict", 409, filetransfer.ErrConflict.Message},
		{"internal sentinel", filetransfer.ErrInternal, "internal_error", 500, internalErrorMessage},
		{"internal with path", &filetransfer.Error{Code: filetransfer.CodeInternalError, Message: `open C:\data\secret\token-abc: denied`}, "internal_error", 500, internalErrorMessage},
		{"unknown code", &filetransfer.Error{Code: "not_a_contract_code", Message: "raw /secret/path"}, "internal_error", 500, internalErrorMessage},
		{"unknown error", errors.New(`disk C:\private\path failed with token-xyz`), "internal_error", 500, internalErrorMessage},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			herr := engineError(tc.err)
			if herr == nil {
				t.Fatal("engineError returned nil")
			}
			if herr.Code != tc.wantCode {
				t.Fatalf("code = %q, want %q", herr.Code, tc.wantCode)
			}
			rec := writeErrorForTest(t, herr)
			env := assertAPIError(t, rec, tc.wantStatus, tc.wantCode)
			if env.Error.Message != tc.wantMessage {
				t.Fatalf("message = %q, want %q", env.Error.Message, tc.wantMessage)
			}
			body := rec.Body.String()
			for _, needle := range []string{`C:\data`, `C:\private`, "secret/path", "token-abc", "token-xyz", "denied", "raw "} {
				if strings.Contains(body, needle) {
					t.Fatalf("error body leaks %q: %s", needle, body)
				}
			}
		})
	}
	if engineError(nil) != nil {
		t.Fatal("engineError(nil) must be nil")
	}
}

func TestPolicyErrorMapping(t *testing.T) {
	cases := []struct {
		name string
		err  error
		want *httpError
	}{
		{"nil", nil, nil},
		{"engine not found", filetransfer.ErrNotFound, &httpError{Code: "not_found", Message: filetransfer.ErrNotFound.Message}},
		{"policy unauthorized", NewPolicyError("unauthorized", "Authentication required"), &httpError{Code: "unauthorized", Message: "Authentication required"}},
		{"policy empty message", &PolicyError{Code: "expired"}, &httpError{Code: "expired", Message: defaultErrorMessages["expired"]}},
		{"policy unknown code", NewPolicyError("weird_code", "x"), forbiddenError()},
		{"policy internal redacted", NewPolicyError("internal_error", `C:\secret\path`), internalError()},
		{"generic error", errors.New("boom C:\\secret"), forbiddenError()},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := policyHTTPError(tc.err)
			if tc.want == nil {
				if got != nil {
					t.Fatalf("got %+v, want nil", got)
				}
				return
			}
			if got == nil || got.Code != tc.want.Code || got.Message != tc.want.Message {
				t.Fatalf("got %+v, want code %q message %q", got, tc.want.Code, tc.want.Message)
			}
		})
	}
	// PolicyError.Error never panics and is readable.
	var nilErr *PolicyError
	if nilErr.Error() != "" {
		t.Fatalf("nil PolicyError.Error = %q", nilErr.Error())
	}
	if got := NewPolicyError("forbidden", "nope").Error(); got != "forbidden: nope" {
		t.Fatalf("PolicyError.Error = %q", got)
	}
	if got := (&PolicyError{Code: "forbidden"}).Error(); got != "forbidden" {
		t.Fatalf("PolicyError.Error = %q", got)
	}
}

func TestErrorEnvelopeSanitization(t *testing.T) {
	longMessage := "line1\r\nline2 " + strings.Repeat("x", 1000)
	longDetail := strings.Repeat("y", 1000) + "\n"
	rec := writeErrorForTest(t, &httpError{
		Code:    "validation_error",
		Message: longMessage,
		Details: map[string]string{"field": strings.Repeat("f", 200), "reason": longDetail},
	})
	env := assertAPIError(t, rec, http.StatusBadRequest, "validation_error")
	if strings.ContainsAny(env.Error.Message, "\r\n") {
		t.Fatalf("message contains newline: %q", env.Error.Message)
	}
	if len([]rune(env.Error.Message)) > maxErrorMessageLength {
		t.Fatalf("message length = %d, want <= %d", len([]rune(env.Error.Message)), maxErrorMessageLength)
	}
	for k, v := range env.Error.Details {
		if strings.ContainsAny(v, "\r\n") {
			t.Fatalf("detail %q contains newline", k)
		}
		if len([]rune(v)) > maxErrorDetailValueLength+1 {
			t.Fatalf("detail %q length = %d", k, len([]rune(v)))
		}
	}

	// Unknown codes and nil errors become redacted 500 responses.
	for _, herr := range []*httpError{
		{Code: "not_a_code", Message: "leak C:\\secret"},
		nil,
		{Code: "", Message: "leak C:\\secret"},
	} {
		rec := writeErrorForTest(t, herr)
		env := assertAPIError(t, rec, http.StatusInternalServerError, "internal_error")
		if env.Error.Message != internalErrorMessage {
			t.Fatalf("message = %q", env.Error.Message)
		}
		if strings.Contains(rec.Body.String(), "secret") {
			t.Fatalf("body leaked details: %s", rec.Body.String())
		}
	}
	// handler_error is a canonical code, but its message is still redacted.
	rec = writeErrorForTest(t, &httpError{Code: "handler_error", Message: "leak C:\\secret"})
	env = assertAPIError(t, rec, http.StatusInternalServerError, "handler_error")
	if env.Error.Message != internalErrorMessage {
		t.Fatalf("handler_error message = %q", env.Error.Message)
	}
}
