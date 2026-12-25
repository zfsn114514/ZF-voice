package hostruntime

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
)

// ShutdownPhase describes the current step of the ordered host shutdown.
// Phases are reported through the existing LiveKitStatus.Detail field while
// the management API is still serving, without changing the frozen five-
// dimension status JSON schema.
type ShutdownPhase int

const (
	PhaseRunning ShutdownPhase = iota
	PhaseStoppingAPI
	PhaseStoppingLiveKit
	PhaseForceTerminating
	PhaseCompleted
)

// Shutdown policy bounds and defaults. The default total budget is 40s, which
// fits inside the SCM StopPending WaitHint (45s) configured in servicecontrol.
const (
	MaxShutdownStepTimeout = time.Minute
	MaxForceKillGrace      = 10 * time.Second

	DefaultAPIShutdownTimeout = 12 * time.Second
	DefaultLiveKitStopTimeout = 15 * time.Second
	DefaultForceKillTimeout   = 10 * time.Second
	DefaultForceKillGrace     = 3 * time.Second
)

// ShutdownPolicy controls the ordered shutdown budget.
type ShutdownPolicy struct {
	// APITimeout bounds waiting for the management API to close its listeners
	// and all active IPC sessions.
	APITimeout time.Duration
	// LiveKitTimeout bounds waiting for the LiveKit supervisor to terminate the
	// child process after its context is cancelled.
	LiveKitTimeout time.Duration
	// ForceKillTimeout is passed to the force-stop hook (Windows Job Object
	// termination) when the supervisor does not exit in time.
	ForceKillTimeout time.Duration
	// ForceKillGrace bounds waiting for the child exit after force termination.
	ForceKillGrace time.Duration
}

func DefaultShutdownPolicy() ShutdownPolicy {
	return ShutdownPolicy{
		APITimeout:       DefaultAPIShutdownTimeout,
		LiveKitTimeout:   DefaultLiveKitStopTimeout,
		ForceKillTimeout: DefaultForceKillTimeout,
		ForceKillGrace:   DefaultForceKillGrace,
	}
}

// Normalize rejects negative values and clamps each upper bound.
func (p ShutdownPolicy) Normalize() (ShutdownPolicy, error) {
	if p.APITimeout < 0 || p.LiveKitTimeout < 0 || p.ForceKillTimeout < 0 || p.ForceKillGrace < 0 {
		return ShutdownPolicy{}, errors.New("negative shutdown timeout")
	}
	d := DefaultShutdownPolicy()
	if p.APITimeout == 0 {
		p.APITimeout = d.APITimeout
	}
	if p.LiveKitTimeout == 0 {
		p.LiveKitTimeout = d.LiveKitTimeout
	}
	if p.ForceKillTimeout == 0 {
		p.ForceKillTimeout = d.ForceKillTimeout
	}
	if p.ForceKillGrace == 0 {
		p.ForceKillGrace = d.ForceKillGrace
	}
	if p.APITimeout > MaxShutdownStepTimeout {
		p.APITimeout = MaxShutdownStepTimeout
	}
	if p.LiveKitTimeout > MaxShutdownStepTimeout {
		p.LiveKitTimeout = MaxShutdownStepTimeout
	}
	if p.ForceKillTimeout > MaxShutdownStepTimeout {
		p.ForceKillTimeout = MaxShutdownStepTimeout
	}
	if p.ForceKillGrace > MaxForceKillGrace {
		p.ForceKillGrace = MaxForceKillGrace
	}
	return p, nil
}

// TotalBudget returns the worst-case orderly shutdown duration.
func (p ShutdownPolicy) TotalBudget() time.Duration {
	p, _ = p.Normalize()
	return p.APITimeout + p.LiveKitTimeout + p.ForceKillTimeout + p.ForceKillGrace
}

// ShutdownDeps injects the components stopped by RunShutdown. ForceStopLiveKit
// may be nil; when present it is called only after LiveKitTimeout expires.
type ShutdownDeps struct {
	CancelAPI        func()
	APIFinished      <-chan struct{}
	CancelLiveKit    func()
	LiveKitDone      <-chan struct{}
	ForceStopLiveKit func(timeout time.Duration) error
}

// ShutdownReport records the exact outcome of every shutdown step. Errors are
// never hidden: an API failure or an unconfirmed LiveKit termination produces
// a non-nil Err().
type ShutdownReport struct {
	Order          []ShutdownPhase
	APIStopped     bool
	LiveKitStopped bool
	Forced         bool
	Errors         []error
}

func (r *ShutdownReport) Err() error {
	if r == nil || len(r.Errors) == 0 {
		return nil
	}
	return errors.Join(r.Errors...)
}

// RunShutdown executes the ordered stop sequence:
//  1. stop management API (IPC listener/active sessions and loopback HTTP)
//  2. stop the LiveKit supervisor/child process
//  3. wait for exit; on timeout force-terminate the process tree and re-check
//  4. return to the service host with an honest success/failure report
//
// Even if step 1 fails or times out, step 2 still runs so a service exit does
// not leave an orphan LiveKit process. The provided ctx is only used to cancel
// the shutdown sequence itself; callers normally pass context.Background().
func RunShutdown(ctx context.Context, deps ShutdownDeps, policy ShutdownPolicy, onPhase func(ShutdownPhase)) ShutdownReport {
	policy, err := policy.Normalize()
	report := ShutdownReport{}
	if err != nil {
		report.Errors = append(report.Errors, fmt.Errorf("invalid shutdown policy: %w", err))
		return report
	}
	if deps.APIFinished == nil || deps.LiveKitDone == nil {
		report.Errors = append(report.Errors, errors.New("shutdown dependencies are incomplete"))
		return report
	}
	setPhase := func(p ShutdownPhase) {
		report.Order = append(report.Order, p)
		if onPhase != nil {
			onPhase(p)
		}
	}

	// Step 1: management API and active IPC sessions.
	setPhase(PhaseStoppingAPI)
	if deps.CancelAPI != nil {
		deps.CancelAPI()
	}
	timer := time.NewTimer(policy.APITimeout)
	select {
	case <-deps.APIFinished:
		report.APIStopped = true
	case <-timer.C:
		report.Errors = append(report.Errors, errors.New("management API shutdown timed out"))
	case <-ctx.Done():
		timer.Stop()
		report.Errors = append(report.Errors, errors.New("management API shutdown cancelled"))
		return report
	}
	timer.Stop()

	// Step 2: LiveKit supervisor and child process.
	setPhase(PhaseStoppingLiveKit)
	if deps.CancelLiveKit != nil {
		deps.CancelLiveKit()
	}
	timer = time.NewTimer(policy.LiveKitTimeout)
	select {
	case <-deps.LiveKitDone:
		report.LiveKitStopped = true
	case <-timer.C:
	case <-ctx.Done():
		timer.Stop()
		report.Errors = append(report.Errors, errors.New("LiveKit shutdown cancelled"))
		return report
	}
	timer.Stop()

	// Step 3: bounded force termination and exit confirmation.
	if !report.LiveKitStopped {
		setPhase(PhaseForceTerminating)
		report.Forced = true
		if deps.ForceStopLiveKit == nil {
			report.Errors = append(report.Errors, errors.New("LiveKit supervisor did not exit within timeout and no force-stop hook is available"))
		} else if forceErr := deps.ForceStopLiveKit(policy.ForceKillTimeout); forceErr != nil {
			report.Errors = append(report.Errors, fmt.Errorf("LiveKit force termination failed: %w", forceErr))
		}
		grace := time.NewTimer(policy.ForceKillGrace)
		select {
		case <-deps.LiveKitDone:
			report.LiveKitStopped = true
		case <-grace.C:
			report.Errors = append(report.Errors, errors.New("LiveKit child exit timed out after force termination"))
		case <-ctx.Done():
			grace.Stop()
			report.Errors = append(report.Errors, errors.New("LiveKit force termination wait cancelled"))
			return report
		}
		grace.Stop()
	}

	setPhase(PhaseCompleted)
	return report
}

// StatusDetailForPhase returns a fixed, non-sensitive phase description for
// the existing LiveKitStatus.Detail field while shutdown is in progress.
func StatusDetailForPhase(p ShutdownPhase) string {
	switch p {
	case PhaseStoppingAPI:
		return "host stop in progress: stopping management API and active IPC sessions"
	case PhaseStoppingLiveKit:
		return "host stop in progress: stopping supervised LiveKit process"
	case PhaseForceTerminating:
		return "host stop in progress: forcing termination of LiveKit process"
	case PhaseCompleted:
		return "host stop in progress: completing service exit"
	default:
		return ""
	}
}

// stoppingStatusProvider annotates status responses with the live shutdown
// phase. Management state stays "running" while IPC still answers (the API is
// genuinely alive) and all five-dimension invariants remain intact.
type stoppingStatusProvider struct {
	base  hoststatus.SnapshotProvider
	phase func() ShutdownPhase
}

func (s stoppingStatusProvider) Snapshot(ctx context.Context) hoststatus.StatusSnapshot {
	snap := s.base.Snapshot(ctx)
	if s.phase != nil {
		if detail := StatusDetailForPhase(s.phase()); detail != "" {
			snap.LiveKit.Detail = detail
		}
	}
	hoststatus.NormalizeSnapshot(&snap)
	return snap
}

// phaseTracker is a concurrency-safe holder for the current shutdown phase.
type phaseTracker struct {
	mu    sync.Mutex
	phase ShutdownPhase
}

func (p *phaseTracker) get() ShutdownPhase {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.phase
}

func (p *phaseTracker) set(phase ShutdownPhase) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.phase = phase
}

func (p *phaseTracker) detail() string {
	return StatusDetailForPhase(p.get())
}

// summarizeReportErrors returns fixed error categories for event logging,
// never raw error strings that could include paths or endpoints.
func summarizeReportErrors(report ShutdownReport) string {
	if len(report.Errors) == 0 {
		return "none"
	}
	parts := make([]string, 0, len(report.Errors))
	for _, err := range report.Errors {
		msg := err.Error()
		switch {
		case strings.Contains(msg, "management API shutdown"):
			parts = append(parts, "api-stop-failed")
		case strings.Contains(msg, "force termination"):
			parts = append(parts, "force-kill-failed")
		case strings.Contains(msg, "LiveKit"):
			parts = append(parts, "livekit-stop-failed")
		default:
			parts = append(parts, "shutdown-failed")
		}
	}
	return strings.Join(parts, ",")
}
