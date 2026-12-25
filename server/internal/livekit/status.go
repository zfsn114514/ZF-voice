package livekit

import (
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
)

var secretKeyValuePattern = regexp.MustCompile(`(?i)(api[_-]?secret|api[_-]?key|password|secret|token)\s*[:=]\s*[^\s,;"']+`)

// StatusTracker records LiveKit process and health transitions for the
// management status API. It is safe for concurrent use and never stores secrets.
type StatusTracker struct {
	mu     sync.Mutex
	status hoststatus.LiveKitStatus
}

// NewStatusTracker returns a managed tracker in the stopped/unknown state.
func NewStatusTracker() *StatusTracker {
	return &StatusTracker{
		status: hoststatus.LiveKitStatus{
			Managed: true,
			Process: hoststatus.LiveKitProcessStatus{
				State:       hoststatus.ProcessStateStopped,
				Running:     false,
				PID:         0,
				MaxRestarts: DefaultRestartPolicy().MaxRestarts,
			},
			Health: hoststatus.LiveKitHealthStatus{
				State: hoststatus.HealthStateUnknown,
				Ready: false,
			},
		},
	}
}

// LiveKitStatus returns a consistent snapshot. A process that is not running
// can never report health readiness.
func (t *StatusTracker) LiveKitStatus() hoststatus.LiveKitStatus {
	t.mu.Lock()
	defer t.mu.Unlock()
	s := t.status
	if !s.Process.Running {
		s.Process.PID = 0
		s.Health.Ready = false
	}
	return s
}

func (t *StatusTracker) SetMaxRestarts(n int) {
	if n < 0 {
		n = 0
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status.Process.MaxRestarts = n
}

func (t *StatusTracker) MarkStarting() {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status.Process.State = hoststatus.ProcessStateStarting
	t.status.Process.Running = false
	t.status.Process.PID = 0
	t.status.Process.LastError = ""
	t.status.Health.State = hoststatus.HealthStateChecking
	t.status.Health.Ready = false
	t.status.Health.LastError = ""
}

func (t *StatusTracker) MarkProcessStarted(pid int, startedAt time.Time) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status.Process.State = hoststatus.ProcessStateRunning
	t.status.Process.Running = true
	t.status.Process.PID = pid
	t.status.Process.LastError = ""
	if !startedAt.IsZero() {
		t.status.Process.StartedAt = startedAt.UTC().Format(time.RFC3339Nano)
	}
	t.status.Health.State = hoststatus.HealthStateChecking
	t.status.Health.Ready = false
	t.status.Health.LastError = ""
}

func (t *StatusTracker) SetRestartCount(n int) {
	if n < 0 {
		n = 0
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status.Process.RestartCount = n
}

func (t *StatusTracker) MarkRestarting(restartCount int, reason error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status.Process.State = hoststatus.ProcessStateRestarting
	t.status.Process.Running = false
	t.status.Process.PID = 0
	t.status.Process.RestartCount = restartCount
	t.status.Process.LastExitAt = time.Now().UTC().Format(time.RFC3339Nano)
	t.status.Process.LastError = sanitizeStatusError(reason)
	t.status.Health.State = hoststatus.HealthStateUnknown
	t.status.Health.Ready = false
	t.status.Health.ConsecutiveFailures = 0
	t.status.Health.LastError = ""
}

func (t *StatusTracker) MarkFailed(err error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status.Process.State = hoststatus.ProcessStateFailed
	t.status.Process.Running = false
	t.status.Process.PID = 0
	t.status.Process.LastExitAt = time.Now().UTC().Format(time.RFC3339Nano)
	t.status.Process.LastError = sanitizeStatusError(err)
	if t.status.Process.LastError == "" {
		t.status.Process.LastError = "LiveKit supervision stopped with an unrecoverable error"
	}
	t.status.Health.Ready = false
	if t.status.Health.State == hoststatus.HealthStateHealthy || t.status.Health.State == hoststatus.HealthStateChecking {
		t.status.Health.State = hoststatus.HealthStateUnhealthy
	}
	t.status.Health.LastError = t.status.Process.LastError
}

func (t *StatusTracker) MarkStopped() {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status.Process.State = hoststatus.ProcessStateStopped
	t.status.Process.Running = false
	t.status.Process.PID = 0
	t.status.Process.LastError = ""
	t.status.Health.State = hoststatus.HealthStateUnknown
	t.status.Health.Ready = false
	t.status.Health.ConsecutiveFailures = 0
	t.status.Health.LastError = ""
}

// SetHealth records a probe outcome. A ready result is ignored by
// LiveKitStatus() when the process is not running.
func (t *StatusTracker) SetHealth(state string, ready bool, latency time.Duration, err error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.status.Health.State = state
	t.status.Health.Ready = ready
	t.status.Health.LastCheckedAt = time.Now().UTC().Format(time.RFC3339Nano)
	if latency > 0 {
		t.status.Health.LatencyMillis = latency.Milliseconds()
	} else {
		t.status.Health.LatencyMillis = 0
	}
	if ready {
		t.status.Health.ConsecutiveFailures = 0
		t.status.Health.LastError = ""
	} else {
		t.status.Health.ConsecutiveFailures++
		t.status.Health.LastError = sanitizeStatusError(err)
	}
}

func sanitizeStatusError(err error) string {
	if err == nil {
		return ""
	}
	s := strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, err.Error())
	s = strings.Join(strings.Fields(s), " ")
	s = secretKeyValuePattern.ReplaceAllString(s, "$1=[redacted]")
	const maxLen = 512
	if len(s) > maxLen {
		s = strings.TrimSpace(s[:maxLen]) + "..."
	}
	return s
}
