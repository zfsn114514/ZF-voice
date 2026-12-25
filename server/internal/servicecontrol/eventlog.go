// Package servicecontrol provides Windows Service lifecycle control, bounded
// SCM recovery, and redacted Windows Application event logging.
package servicecontrol

import (
	"context"
	"errors"
	"fmt"
	"os"
	"regexp"
	"strings"
	"unicode/utf8"
)

// EventSource is the Windows Application event log source used by ZFVoice.
const EventSource = "ZFVoiceHost"

// MaxEventMessageBytes bounds each event payload so that malformed or noisy
// diagnostics cannot flood the Windows event log.
const MaxEventMessageBytes = 512

// EventLevel maps to Windows ReportEvent entry types.
type EventLevel int

const (
	EventInfo EventLevel = iota + 1
	EventWarning
	EventError
)

// EventID values stay within 1..1000 so they remain compatible with the
// EventCreate.exe message file registered by InstallEventSource.
type EventID uint32

const (
	EventServiceStarted     EventID = 101
	EventServiceStopped     EventID = 102
	EventServiceFailed      EventID = 201
	EventRecoveryConfigured EventID = 202
	EventLiveKitStarted     EventID = 301
	EventLiveKitStopped     EventID = 302
	EventLiveKitFailed      EventID = 303
	EventShutdownDegraded   EventID = 304
)

// ErrEventLogUnsupported is returned on non-Windows platforms where the
// Windows Application event log does not exist.
var ErrEventLogUnsupported = errors.New("Windows Application event log is unavailable on this platform")

// EventField is a single allow-listed structured attribute. Only whitelisted
// keys are accepted and every value is sanitized before being written.
type EventField struct {
	Key   string
	Value string
}

var allowedEventFieldKeys = map[string]struct{}{
	"service":     {},
	"reason":      {},
	"stage":       {},
	"component":   {},
	"version":     {},
	"attempt":     {},
	"delay_ms":    {},
	"timeout_ms":  {},
	"reset_hours": {},
	"max_retries": {},
	"pid":         {},
	"exit_code":   {},
}

var (
	urlPattern              = regexp.MustCompile(`(?i)\b[a-z][a-z0-9+.-]*://[^\s"'<>]+`)
	secretAssignmentPattern = regexp.MustCompile(
		`(?i)\b(api[_-]?key|api[_-]?secret|secret|token|password|passwd|authorization|bearer|session|cookie|private[_-]?key|credential|client_nonce|server_nonce|api_key_hash)\b["']?\s*[:=]\s*["']?[^\s,;"'}\]]+`,
	)
	bearerPattern   = regexp.MustCompile(`(?i)\bbearer\s+[A-Za-z0-9._~+/=-]+`)
	userHomePattern = regexp.MustCompile(`(?i)(?:[A-Za-z]:\\Users\\|/home/|/Users/)[^\s"',;]+`)
	blobPattern     = regexp.MustCompile(`\b[A-Za-z0-9+/]{40,}={0,2}\b`)
)

// Sanitize removes URL, credential, token, user-profile path and high-entropy
// blob material from free-form text and bounds its length. It is a
// defense-in-depth filter: callers should still pass structured EventField
// values and map raw errors through ErrorCategory instead of raw err.Error().
func Sanitize(input string) string {
	s := input
	// Apply redactions in order so credential assignments that embed URLs
	// are fully replaced before generic URL scrubbing.
	s = bearerPattern.ReplaceAllString(s, "Bearer [redacted]")
	s = secretAssignmentPattern.ReplaceAllString(s, "[redacted]")
	s = urlPattern.ReplaceAllString(s, "[url-redacted]")
	s = userHomePattern.ReplaceAllString(s, "[user-redacted]")
	s = blobPattern.ReplaceAllString(s, "[blob-redacted]")
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > MaxEventMessageBytes {
		cut := MaxEventMessageBytes
		for cut > 0 && !utf8.RuneStart(s[cut]) {
			cut--
		}
		s = strings.TrimSpace(s[:cut])
	}
	return s
}

// ErrorCategory converts an arbitrary error into a fixed, non-sensitive reason
// label. Raw error strings (which may contain paths, URLs or secrets) are
// never written to the Windows event log.
func ErrorCategory(err error) string {
	switch {
	case err == nil:
		return "none"
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	case errors.Is(err, context.Canceled):
		return "cancelled"
	case errors.Is(err, os.ErrNotExist):
		return "not-found"
	case errors.Is(err, os.ErrPermission):
		return "permission-denied"
	case errors.Is(err, ErrEventLogUnsupported):
		return "platform-unsupported"
	default:
		return "unspecified-failure"
	}
}

// SafeReasonField returns an allow-listed reason field derived from err.
func SafeReasonField(err error) EventField {
	return EventField{Key: "reason", Value: ErrorCategory(err)}
}

// eventWriter is the platform sink, overridable in tests to verify the exact
// sanitized payload without touching the Windows Application event log.
var eventWriter = writeEventLog

// WriteEvent writes a sanitized, structured event to the Windows Application
// event log. On non-Windows platforms it is a safe no-op returning nil so
// development and CI are unaffected. Event log errors are returned to the
// caller and must never be used to mask a more important lifecycle failure.
func WriteEvent(level EventLevel, id EventID, fields ...EventField) error {
	if level < EventInfo || level > EventError {
		return errors.New("invalid Windows event log level")
	}
	if id == 0 {
		return errors.New("invalid Windows event log identifier")
	}
	var parts []string
	for _, f := range fields {
		if _, ok := allowedEventFieldKeys[f.Key]; !ok {
			continue
		}
		value := Sanitize(f.Value)
		if value == "" {
			continue
		}
		parts = append(parts, f.Key+"="+value)
	}
	msg := Sanitize(strings.Join(parts, "; "))
	if msg == "" {
		msg = "status event"
	}
	return eventWriter(level, id, msg)
}

// EventLogAvailable reports whether the host can write Windows Application
// events. It never touches the registry or event log itself.
func EventLogAvailable() bool {
	return eventLogAvailable()
}

// InstallEventSource registers the ZFVoiceHost event source in the Application
// log. Existing registrations are treated as success. It is a best-effort step
// during service installation and must not abort installation if the registry
// is unavailable.
func InstallEventSource() error {
	return installEventSource()
}

// RemoveEventSource removes the ZFVoiceHost event source during uninstall.
func RemoveEventSource() error {
	return removeEventSource()
}

// FormatEventMessage is a pure helper for tests and diagnostics; it returns
// the exact sanitized message that WriteEvent would pass to ReportEvent.
func FormatEventMessage(fields ...EventField) string {
	var parts []string
	for _, f := range fields {
		if _, ok := allowedEventFieldKeys[f.Key]; !ok {
			continue
		}
		value := Sanitize(f.Value)
		if value != "" {
			parts = append(parts, f.Key+"="+value)
		}
	}
	msg := Sanitize(strings.Join(parts, "; "))
	if msg == "" {
		msg = "status event"
	}
	return msg
}

// String implements fmt.Stringer for EventLevel.
func (l EventLevel) String() string {
	switch l {
	case EventInfo:
		return "info"
	case EventWarning:
		return "warning"
	case EventError:
		return "error"
	default:
		return fmt.Sprintf("unknown(%d)", int(l))
	}
}
