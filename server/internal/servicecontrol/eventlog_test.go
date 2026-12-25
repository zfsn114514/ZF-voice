package servicecontrol

import (
	"context"
	"errors"
	"os"
	"runtime"
	"strings"
	"testing"
)

func TestSanitizeRedactsSecretsTokensAndPublicURLs(t *testing.T) {
	cases := []struct {
		name    string
		input   string
		forbid  []string
		require []string
	}{
		{
			name:    "public URL with query token",
			input:   "probe failed for https://voice.example.com:8443/room?token=supersecret123",
			forbid:  []string{"https://", "voice.example.com", "supersecret123", "8443"},
			require: []string{"[url-redacted]"},
		},
		{
			name:    "wss URL",
			input:   "connect wss://livekit.example.org/ws?access_token=abc",
			forbid:  []string{"wss://", "livekit.example.org", "access_token", "abc"},
			require: []string{"[url-redacted]"},
		},
		{
			name:    "credential assignments",
			input:   `api_secret="s3cr3tVal" api_key=k123 password=pw token=tok session=sess`,
			forbid:  []string{"s3cr3tVal", "k123", "pw", "tok", "sess"},
			require: []string{"[redacted]"},
		},
		{
			name:    "bearer header",
			input:   "authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig",
			forbid:  []string{"eyJhbGciOiJIUzI1NiJ9", "payload.sig"},
			require: []string{"[redacted]"},
		},
		{
			name:    "user profile paths",
			input:   `failed reading C:\Users\Alice\AppData\Roaming\ZFVoice\config.yaml and /home/bob/.zfvoice`,
			forbid:  []string{"Alice", "bob", "AppData", ".zfvoice"},
			require: []string{"[user-redacted]"},
		},
		{
			name:    "high entropy blob",
			input:   "DPAPI blob AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
			forbid:  []string{"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
			require: []string{"[blob-redacted]"},
		},
		{
			name:    "control characters and newlines",
			input:   "stage=stop\n\u0000detail=ok\r\n",
			forbid:  []string{"\n", "\r", "\x00"},
			require: []string{"stage=stop detail=ok"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := Sanitize(tc.input)
			for _, forbidden := range tc.forbid {
				if strings.Contains(got, forbidden) {
					t.Fatalf("Sanitize(%q) leaked %q: %q", tc.input, forbidden, got)
				}
			}
			for _, required := range tc.require {
				if !strings.Contains(got, required) {
					t.Fatalf("Sanitize(%q) missing %q: %q", tc.input, required, got)
				}
			}
		})
	}
}

func TestSanitizeTruncatesWithoutSplittingUTF8(t *testing.T) {
	input := strings.Repeat("进", 400)
	got := Sanitize(input)
	if len(got) > MaxEventMessageBytes {
		t.Fatalf("Sanitize length = %d, want <= %d", len(got), MaxEventMessageBytes)
	}
	if strings.ContainsRune(got, '\uFFFD') {
		t.Fatalf("Sanitize split a UTF-8 rune: %q", got)
	}
	if got == "" {
		t.Fatal("Sanitize returned empty string")
	}
}

func TestFormatEventMessageAllowlistsKeys(t *testing.T) {
	msg := FormatEventMessage(
		EventField{Key: "service", Value: "ZFVoiceHost"},
		EventField{Key: "api_secret", Value: "must-not-appear"},
		EventField{Key: "reason", Value: "https://voice.example.com:8443/api_secret=leak"},
		EventField{Key: "max_retries", Value: "3"},
	)
	if strings.Contains(msg, "must-not-appear") || strings.Contains(msg, "voice.example.com") || strings.Contains(msg, "api_secret") {
		t.Fatalf("FormatEventMessage leaked sensitive content: %q", msg)
	}
	if !strings.Contains(msg, "service=ZFVoiceHost") || !strings.Contains(msg, "max_retries=3") {
		t.Fatalf("FormatEventMessage dropped safe fields: %q", msg)
	}
	if got := FormatEventMessage(EventField{Key: "invalid", Value: "x"}); got != "status event" {
		t.Fatalf("empty fallback = %q, want status event", got)
	}
}

type recordedEvent struct {
	level EventLevel
	id    EventID
	msg   string
}

func TestWriteEventLevelsAndRedaction(t *testing.T) {
	var recorded []recordedEvent
	orig := eventWriter
	eventWriter = func(level EventLevel, id EventID, msg string) error {
		recorded = append(recorded, recordedEvent{level, id, msg})
		return nil
	}
	t.Cleanup(func() { eventWriter = orig })

	levels := []EventLevel{EventInfo, EventWarning, EventError}
	ids := []EventID{EventServiceStarted, EventLiveKitFailed, EventShutdownDegraded}
	for i, level := range levels {
		if err := WriteEvent(level, ids[i], SafeReasonField(errors.New("https://voice.example.com:8443/api_secret=abc")),
			EventField{Key: "stage", Value: "stop"}); err != nil {
			t.Fatalf("WriteEvent(%v) error = %v", level, err)
		}
	}
	if len(recorded) != len(levels) {
		t.Fatalf("got %d events, want %d", len(recorded), len(levels))
	}
	for i, ev := range recorded {
		if ev.level != levels[i] || ev.id != ids[i] {
			t.Fatalf("event %d = %+v, want level=%v id=%v", i, ev, levels[i], ids[i])
		}
		if strings.Contains(ev.msg, "voice.example.com") || strings.Contains(ev.msg, "abc") {
			t.Fatalf("event %d leaked sensitive text: %q", i, ev.msg)
		}
		if !strings.Contains(ev.msg, "reason=unspecified-failure") || !strings.Contains(ev.msg, "stage=stop") {
			t.Fatalf("event %d missing expected fields: %q", i, ev.msg)
		}
	}
}

func TestWriteEventRejectsInvalidLevelAndID(t *testing.T) {
	if err := WriteEvent(0, EventServiceStarted); err == nil {
		t.Fatal("WriteEvent accepted level 0")
	}
	if err := WriteEvent(EventError, 0); err == nil {
		t.Fatal("WriteEvent accepted zero ID")
	}
	if runtime.GOOS == "windows" && !EventLogAvailable() {
		t.Fatal("Windows host must report event log availability")
	}
}

func TestWriteEventPropagatesSinkError(t *testing.T) {
	orig := eventWriter
	sinkErr := errors.New("eventlog unavailable")
	eventWriter = func(EventLevel, EventID, string) error { return sinkErr }
	t.Cleanup(func() { eventWriter = orig })
	if err := WriteEvent(EventError, EventServiceFailed, SafeReasonField(sinkErr)); !errors.Is(err, sinkErr) {
		t.Fatalf("WriteEvent error = %v, want %v", err, sinkErr)
	}
}

func TestErrorCategoryNeverLeaksRawErrorText(t *testing.T) {
	cases := []struct {
		err  error
		want string
	}{
		{nil, "none"},
		{context.DeadlineExceeded, "timeout"},
		{context.Canceled, "cancelled"},
		{os.ErrNotExist, "not-found"},
		{os.ErrPermission, "permission-denied"},
		{ErrEventLogUnsupported, "platform-unsupported"},
		{errors.New("https://secret.example.com?token=abc"), "unspecified-failure"},
	}
	for _, tc := range cases {
		if got := ErrorCategory(tc.err); got != tc.want {
			t.Fatalf("ErrorCategory(%v) = %q, want %q", tc.err, got, tc.want)
		}
	}
}
