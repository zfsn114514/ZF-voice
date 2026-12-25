package servicecontrol

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

// Bounds for Windows Service Control Manager recovery configuration. These
// caps prevent a misconfigured service from entering an unbounded restart loop
// or exceeding the SCM 32-bit reset-period field.
const (
	MinRecoveryDelay       = time.Second
	MaxRecoveryDelay       = 10 * time.Minute
	MinRecoveryResetPeriod = time.Hour
	MaxRecoveryResetPeriod = 30 * 24 * time.Hour
	MaxRecoveryFailures    = 10
	MaxRecoveryFactor      = 5

	DefaultRecoveryFirstDelay  = 10 * time.Second
	DefaultRecoveryMaxDelay    = 60 * time.Second
	DefaultRecoveryFactor      = 3
	DefaultRecoveryResetPeriod = 24 * time.Hour
	DefaultRecoveryMaxFailures = 3
)

// RecoveryPolicy configures SCM recovery for the whole Go host service process.
// It is deliberately independent from the LiveKit child-process supervisor
// budget (livekit.DefaultRestartPolicy): SCM restarts the Go service after a
// process-level crash; the LiveKit supervisor restarts only the child process
// inside a running Go service. Neither budget nests inside or overrides the
// other, and both are capped to avoid restart storms.
type RecoveryPolicy struct {
	// FirstDelay is the SCM restart delay after the first failure.
	FirstDelay time.Duration
	// MaxDelay caps the exponentially increasing per-failure delay.
	MaxDelay time.Duration
	// Factor multiplies the delay after each consecutive failure (clamped to
	// [1, MaxRecoveryFactor]). The default of 3 reproduces the approved
	// 10s / 30s / 60s restart cadence.
	Factor int
	// ResetPeriod is the SCM dwResetPeriod after which the failure count resets.
	ResetPeriod time.Duration
	// MaxFailures bounds consecutive automatic restarts; the following action is
	// always ActionNoAction.
	MaxFailures int
}

// RecoveryActionType mirrors the subset of SCM recovery actions used by
// ZFVoice without depending on the Windows-only mgr package.
type RecoveryActionType int

const (
	ActionNoAction RecoveryActionType = iota
	ActionRestart
)

type RecoveryAction struct {
	Type  RecoveryActionType
	Delay time.Duration
}

type RecoveryPlan struct {
	Actions     []RecoveryAction
	ResetPeriod time.Duration
}

// DefaultRecoveryPolicy returns the existing approved SCM recovery cadence:
// 10s, 30s, 60s, then stop restarting, with a 24h failure-count reset period.
func DefaultRecoveryPolicy() RecoveryPolicy {
	return RecoveryPolicy{
		FirstDelay:  DefaultRecoveryFirstDelay,
		MaxDelay:    DefaultRecoveryMaxDelay,
		Factor:      DefaultRecoveryFactor,
		ResetPeriod: DefaultRecoveryResetPeriod,
		MaxFailures: DefaultRecoveryMaxFailures,
	}
}

// NormalizeRecoveryPolicy fills zero fields with defaults, rejects negative
// inputs, and clamps all values to the documented upper bounds. It is pure and
// safe to call on any platform.
func NormalizeRecoveryPolicy(p RecoveryPolicy) (RecoveryPolicy, error) {
	if p.FirstDelay < 0 || p.MaxDelay < 0 || p.ResetPeriod < 0 || p.Factor < 0 || p.MaxFailures < 0 {
		return RecoveryPolicy{}, errors.New("negative SCM recovery policy value")
	}
	d := DefaultRecoveryPolicy()
	if p.FirstDelay == 0 {
		p.FirstDelay = d.FirstDelay
	}
	if p.MaxDelay == 0 {
		p.MaxDelay = d.MaxDelay
	}
	if p.Factor == 0 {
		p.Factor = d.Factor
	}
	if p.ResetPeriod == 0 {
		p.ResetPeriod = d.ResetPeriod
	}
	if p.MaxFailures == 0 {
		p.MaxFailures = d.MaxFailures
	}
	if p.FirstDelay < MinRecoveryDelay {
		p.FirstDelay = MinRecoveryDelay
	}
	if p.FirstDelay > MaxRecoveryDelay {
		p.FirstDelay = MaxRecoveryDelay
	}
	if p.MaxDelay < p.FirstDelay {
		p.MaxDelay = p.FirstDelay
	}
	if p.MaxDelay > MaxRecoveryDelay {
		p.MaxDelay = MaxRecoveryDelay
	}
	if p.Factor < 1 {
		p.Factor = 1
	}
	if p.Factor > MaxRecoveryFactor {
		p.Factor = MaxRecoveryFactor
	}
	if p.ResetPeriod < MinRecoveryResetPeriod {
		p.ResetPeriod = MinRecoveryResetPeriod
	}
	if p.ResetPeriod > MaxRecoveryResetPeriod {
		p.ResetPeriod = MaxRecoveryResetPeriod
	}
	if p.MaxFailures < 1 {
		p.MaxFailures = 1
	}
	if p.MaxFailures > MaxRecoveryFailures {
		p.MaxFailures = MaxRecoveryFailures
	}
	return p, nil
}

// ValidateRecoveryPolicy verifies that an already-normalized policy satisfies
// every bound.
func ValidateRecoveryPolicy(p RecoveryPolicy) error {
	if p.FirstDelay < MinRecoveryDelay || p.FirstDelay > MaxRecoveryDelay {
		return fmt.Errorf("SCM recovery first delay %v out of bounds", p.FirstDelay)
	}
	if p.MaxDelay < p.FirstDelay || p.MaxDelay > MaxRecoveryDelay {
		return fmt.Errorf("SCM recovery max delay %v out of bounds", p.MaxDelay)
	}
	if p.Factor < 1 || p.Factor > MaxRecoveryFactor {
		return fmt.Errorf("SCM recovery factor %d out of bounds", p.Factor)
	}
	if p.ResetPeriod < MinRecoveryResetPeriod || p.ResetPeriod > MaxRecoveryResetPeriod {
		return fmt.Errorf("SCM recovery reset period %v out of bounds", p.ResetPeriod)
	}
	if p.MaxFailures < 1 || p.MaxFailures > MaxRecoveryFailures {
		return fmt.Errorf("SCM recovery max failures %d out of bounds", p.MaxFailures)
	}
	return nil
}

// Plan builds the bounded SCM action sequence. The final action is always
// ActionNoAction so the service never loops indefinitely.
func (p RecoveryPolicy) Plan() (RecoveryPlan, error) {
	norm, err := NormalizeRecoveryPolicy(p)
	if err != nil {
		return RecoveryPlan{}, err
	}
	actions := make([]RecoveryAction, 0, norm.MaxFailures+1)
	delay := norm.FirstDelay
	for i := 0; i < norm.MaxFailures; i++ {
		actions = append(actions, RecoveryAction{Type: ActionRestart, Delay: delay})
		if delay > norm.MaxDelay/time.Duration(norm.Factor) {
			delay = norm.MaxDelay
		} else {
			delay *= time.Duration(norm.Factor)
			if delay > norm.MaxDelay {
				delay = norm.MaxDelay
			}
		}
	}
	actions = append(actions, RecoveryAction{Type: ActionNoAction})
	return RecoveryPlan{Actions: actions, ResetPeriod: norm.ResetPeriod}, nil
}

// RecoveryPolicyFromEnv parses the optional ZFVOICE_SCM_RECOVERY_* overrides.
// Invalid values are rejected rather than silently ignored so that a broken
// deployment configuration fails fast during service installation.
func RecoveryPolicyFromEnv(lookup func(string) string) (RecoveryPolicy, error) {
	p := DefaultRecoveryPolicy()
	if raw := strings.TrimSpace(lookup("ZFVOICE_SCM_RECOVERY_FIRST_DELAY")); raw != "" {
		d, err := time.ParseDuration(raw)
		if err != nil {
			return RecoveryPolicy{}, fmt.Errorf("invalid ZFVOICE_SCM_RECOVERY_FIRST_DELAY: %w", err)
		}
		p.FirstDelay = d
	}
	if raw := strings.TrimSpace(lookup("ZFVOICE_SCM_RECOVERY_MAX_DELAY")); raw != "" {
		d, err := time.ParseDuration(raw)
		if err != nil {
			return RecoveryPolicy{}, fmt.Errorf("invalid ZFVOICE_SCM_RECOVERY_MAX_DELAY: %w", err)
		}
		p.MaxDelay = d
	}
	if raw := strings.TrimSpace(lookup("ZFVOICE_SCM_RECOVERY_FACTOR")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			return RecoveryPolicy{}, fmt.Errorf("invalid ZFVOICE_SCM_RECOVERY_FACTOR: %w", err)
		}
		p.Factor = n
	}
	if raw := strings.TrimSpace(lookup("ZFVOICE_SCM_RECOVERY_RESET_PERIOD")); raw != "" {
		d, err := time.ParseDuration(raw)
		if err != nil {
			return RecoveryPolicy{}, fmt.Errorf("invalid ZFVOICE_SCM_RECOVERY_RESET_PERIOD: %w", err)
		}
		p.ResetPeriod = d
	}
	if raw := strings.TrimSpace(lookup("ZFVOICE_SCM_RECOVERY_MAX_FAILURES")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil {
			return RecoveryPolicy{}, fmt.Errorf("invalid ZFVOICE_SCM_RECOVERY_MAX_FAILURES: %w", err)
		}
		p.MaxFailures = n
	}
	return NormalizeRecoveryPolicy(p)
}

func LoadRecoveryPolicyFromEnv() (RecoveryPolicy, error) {
	return RecoveryPolicyFromEnv(os.Getenv)
}

// Summary returns an allow-listed, event-log-safe summary of the configured
// recovery plan (counts and durations only, never paths or URLs).
func (plan RecoveryPlan) Summary() []EventField {
	restarts := 0
	firstDelay, maxDelay := time.Duration(0), time.Duration(0)
	for _, action := range plan.Actions {
		if action.Type != ActionRestart {
			continue
		}
		if restarts == 0 {
			firstDelay = action.Delay
		}
		if action.Delay > maxDelay {
			maxDelay = action.Delay
		}
		restarts++
	}
	return []EventField{
		{Key: "max_retries", Value: strconv.Itoa(restarts)},
		{Key: "delay_ms", Value: strconv.FormatInt(firstDelay.Milliseconds(), 10)},
		{Key: "timeout_ms", Value: strconv.FormatInt(maxDelay.Milliseconds(), 10)},
		{Key: "reset_hours", Value: strconv.FormatInt(int64(plan.ResetPeriod/time.Hour), 10)},
	}
}
