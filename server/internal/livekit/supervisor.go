package livekit

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
)

// RestartPolicy bounds automatic restarts to avoid an endless crash loop.
type RestartPolicy struct {
	MaxRestarts         int
	BaseDelay           time.Duration
	MaxDelay            time.Duration
	StableAfter         time.Duration
	StartupTimeout      time.Duration
	StartupPollInterval time.Duration
	HealthInterval      time.Duration
	ProbeTimeout        time.Duration
	Probe               *HealthProbe
}

// DefaultRestartPolicy allows five retries with capped exponential backoff and
// reports health readiness every 5 seconds while LiveKit is running.
func DefaultRestartPolicy() RestartPolicy {
	return RestartPolicy{
		MaxRestarts:    5,
		BaseDelay:      2 * time.Second,
		MaxDelay:       1 * time.Minute,
		StableAfter:    5 * time.Minute,
		StartupTimeout: 60 * time.Second,
	}
}

func normalizePolicy(policy RestartPolicy) RestartPolicy {
	if policy.MaxRestarts < 0 {
		policy.MaxRestarts = 0
	}
	if policy.BaseDelay <= 0 {
		policy.BaseDelay = 2 * time.Second
	}
	if policy.MaxDelay < policy.BaseDelay {
		policy.MaxDelay = policy.BaseDelay
	}
	if policy.StableAfter <= 0 {
		policy.StableAfter = 5 * time.Minute
	}
	if policy.StartupTimeout <= 0 {
		policy.StartupTimeout = 60 * time.Second
	}
	if policy.StartupPollInterval <= 0 {
		policy.StartupPollInterval = time.Second
	}
	if policy.HealthInterval <= 0 {
		policy.HealthInterval = 5 * time.Second
	}
	if policy.ProbeTimeout <= 0 {
		policy.ProbeTimeout = 2 * time.Second
	}
	return policy
}

// Supervise starts LiveKit, optionally waits for its health endpoint, and
// restarts it after unexpected exits. Cancellation stops the child process.
func Supervise(ctx context.Context, process *ProcessManager, policy RestartPolicy) error {
	return SuperviseWithStatus(ctx, process, policy, nil)
}

// SuperviseWithStatus behaves like Supervise and additionally publishes process
// and health transitions to tracker (when non-nil) for the management status API.
// Periodic health failures are reported honestly without killing a running SFU.
func SuperviseWithStatus(ctx context.Context, process *ProcessManager, policy RestartPolicy, tracker *StatusTracker) error {
	if process == nil {
		return fmt.Errorf("LiveKit process manager is nil")
	}
	policy = normalizePolicy(policy)
	st := tracker
	if st == nil {
		st = NewStatusTracker()
	}
	st.SetMaxRestarts(policy.MaxRestarts)

	restarts := 0
	for {
		if err := ctx.Err(); err != nil {
			_ = process.Stop(10 * time.Second)
			st.MarkStopped()
			return err
		}
		st.MarkStarting()
		if err := process.Start(); err != nil {
			st.MarkFailed(err)
			return err
		}
		state := process.State()
		st.MarkProcessStarted(state.PID, state.StartedAt)
		started := time.Now()
		var exitErr error
		if policy.Probe != nil {
			exitErr = superviseWithProbe(ctx, process, policy, st)
		} else {
			exitErr = process.Wait(ctx)
		}
		if ctx.Err() != nil {
			_ = process.Stop(10 * time.Second)
			st.MarkStopped()
			return nil
		}
		if time.Since(started) >= policy.StableAfter {
			restarts = 0
			st.SetRestartCount(0)
		}
		if restarts >= policy.MaxRestarts {
			st.MarkFailed(exitErr)
			if exitErr != nil {
				return fmt.Errorf("LiveKit exceeded restart limit after process failure: %w", exitErr)
			}
			return fmt.Errorf("LiveKit exited and exceeded restart limit")
		}
		delay := policy.BaseDelay
		for n := 0; n < restarts && delay < policy.MaxDelay; n++ {
			delay *= 2
			if delay > policy.MaxDelay {
				delay = policy.MaxDelay
			}
		}
		restarts++
		st.MarkRestarting(restarts, exitErr)
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			_ = process.Stop(10 * time.Second)
			st.MarkStopped()
			return nil
		case <-timer.C:
		}
	}
}

func superviseWithProbe(ctx context.Context, process *ProcessManager, policy RestartPolicy, st *StatusTracker) error {
	// Startup readiness phase: health remains "checking" until the first 200.
	readyCtx, cancel := context.WithTimeout(ctx, policy.StartupTimeout)
	defer cancel()

	poll := time.NewTicker(policy.StartupPollInterval)
	defer poll.Stop()
	var lastProbe ProbeResult
	failStartup := func() error {
		state := hoststatus.HealthStateUnhealthy
		err := lastProbe.Err
		if err == nil {
			state = hoststatus.HealthStateTimeout
			err = errors.New("startup readiness deadline expired before a probe completed")
		} else if lastProbe.TimedOut {
			state = hoststatus.HealthStateTimeout
		}
		wrapped := fmt.Errorf("startup readiness probe failed: %w", err)
		st.SetHealth(state, false, lastProbe.Latency, wrapped)
		_ = process.Stop(10 * time.Second)
		return wrapped
	}
	for {
		if readyCtx.Err() != nil {
			return failStartup()
		}
		// Clamp the probe timeout to the remaining startup budget, but base the
		// probe context on ctx so an expiring startup deadline cannot produce a
		// spurious "timeout" classification overwriting the last real probe.
		probeTimeout := policy.ProbeTimeout
		if deadline, ok := readyCtx.Deadline(); ok {
			if remaining := time.Until(deadline); remaining <= 0 {
				return failStartup()
			} else if remaining < probeTimeout {
				probeTimeout = remaining
			}
		}
		probeCtx, probeCancel := context.WithTimeout(ctx, probeTimeout)
		lastProbe = policy.Probe.Probe(probeCtx)
		probeCancel()
		if lastProbe.Err == nil {
			st.SetHealth(hoststatus.HealthStateHealthy, true, lastProbe.Latency, nil)
			break
		}
		if ctx.Err() != nil {
			st.SetHealth(hoststatus.HealthStateChecking, false, lastProbe.Latency, lastProbe.Err)
			return ctx.Err()
		}
		if readyCtx.Err() != nil {
			return failStartup()
		}
		st.SetHealth(hoststatus.HealthStateChecking, false, lastProbe.Latency, lastProbe.Err)
		select {
		case <-readyCtx.Done():
			return failStartup()
		case <-poll.C:
		}
	}

	// Running phase: continue probing periodically so health changes are visible
	// without killing a running process on transient probe failures.
	waitCh := make(chan error, 1)
	go func() { waitCh <- process.Wait(ctx) }()
	stopHealth := make(chan struct{})
	healthDone := make(chan struct{})
	go func() {
		defer close(healthDone)
		ticker := time.NewTicker(policy.HealthInterval)
		defer ticker.Stop()
		for {
			select {
			case <-stopHealth:
				return
			case <-ctx.Done():
				return
			case <-ticker.C:
				if !process.State().Running {
					return
				}
				probeCtx, probeCancel := context.WithTimeout(ctx, policy.ProbeTimeout)
				res := policy.Probe.Probe(probeCtx)
				probeCancel()
				if ctx.Err() != nil {
					return
				}
				if !process.State().Running {
					return
				}
				if res.Err == nil {
					st.SetHealth(hoststatus.HealthStateHealthy, true, res.Latency, nil)
					continue
				}
				state := hoststatus.HealthStateUnhealthy
				if res.TimedOut || errors.Is(probeCtx.Err(), context.DeadlineExceeded) {
					state = hoststatus.HealthStateTimeout
				}
				st.SetHealth(state, false, res.Latency, fmt.Errorf("periodic health probe failed: %w", res.Err))
			}
		}
	}()

	select {
	case err := <-waitCh:
		close(stopHealth)
		<-healthDone
		return err
	case <-ctx.Done():
		close(stopHealth)
		<-healthDone
		return ctx.Err()
	}
}
