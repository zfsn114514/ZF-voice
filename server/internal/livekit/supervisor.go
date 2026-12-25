package livekit

import (
	"context"
	"fmt"
	"time"
)

// RestartPolicy bounds automatic restarts to avoid an endless crash loop.
type RestartPolicy struct {
	MaxRestarts int
	BaseDelay   time.Duration
	MaxDelay    time.Duration
	StableAfter     time.Duration
	StartupTimeout time.Duration
	Probe           *HealthProbe
}

// DefaultRestartPolicy allows five retries with capped exponential backoff.
func DefaultRestartPolicy() RestartPolicy {
	return RestartPolicy{
		MaxRestarts: 5,
		BaseDelay:   2 * time.Second,
		MaxDelay:    1 * time.Minute,
		StableAfter:     5 * time.Minute,
		StartupTimeout: 60 * time.Second,
	}
}

// Supervise starts LiveKit and restarts it after unexpected exits. Cancellation
// stops the child process. This function is not yet wired into the Windows
// Service entrypoint; service integration follows IPC and secret-store design.
func Supervise(ctx context.Context, process *ProcessManager, policy RestartPolicy) error {
	if process == nil {
		return fmt.Errorf("LiveKit process manager is nil")
	}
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

	restarts := 0
	for {
		if err := ctx.Err(); err != nil {
			_ = process.Stop(10 * time.Second)
			return err
		}
		if err := process.Start(); err != nil {
			return err
		}
		started := time.Now()
		var exitErr error
		if policy.Probe != nil {
			readyCtx, cancel := context.WithTimeout(ctx, policy.StartupTimeout)
			exitErr = policy.Probe.WaitReady(readyCtx, time.Second)
			cancel()
			if exitErr != nil && ctx.Err() == nil {
				_ = process.Stop(10 * time.Second)
			} else if exitErr == nil {
				exitErr = process.Wait(ctx)
			}
		} else {
			exitErr = process.Wait(ctx)
		}
		if ctx.Err() != nil {
			_ = process.Stop(10 * time.Second)
			return nil
		}
		if time.Since(started) >= policy.StableAfter {
			restarts = 0
		}
		if restarts >= policy.MaxRestarts {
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
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			if !timer.Stop() {
				<-timer.C
			}
			_ = process.Stop(10 * time.Second)
			return nil
		case <-timer.C:
		}
	}
}
