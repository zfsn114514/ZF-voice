package servicecontrol

import (
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/livekit"
)

func TestDefaultRecoveryPolicyPreservesApprovedCadence(t *testing.T) {
	plan, err := DefaultRecoveryPolicy().Plan()
	if err != nil {
		t.Fatal(err)
	}
	want := []RecoveryAction{
		{Type: ActionRestart, Delay: 10 * time.Second},
		{Type: ActionRestart, Delay: 30 * time.Second},
		{Type: ActionRestart, Delay: 60 * time.Second},
		{Type: ActionNoAction},
	}
	if len(plan.Actions) != len(want) {
		t.Fatalf("actions = %+v, want %+v", plan.Actions, want)
	}
	for i := range want {
		if plan.Actions[i] != want[i] {
			t.Fatalf("action[%d] = %+v, want %+v", i, plan.Actions[i], want[i])
		}
	}
	if plan.ResetPeriod != 24*time.Hour {
		t.Fatalf("ResetPeriod = %v, want 24h", plan.ResetPeriod)
	}
}

func TestNormalizeRecoveryPolicyDefaultsAndCaps(t *testing.T) {
	got, err := NormalizeRecoveryPolicy(RecoveryPolicy{})
	if err != nil {
		t.Fatal(err)
	}
	if got != DefaultRecoveryPolicy() {
		t.Fatalf("zero policy = %+v, want default %+v", got, DefaultRecoveryPolicy())
	}

	got, err = NormalizeRecoveryPolicy(RecoveryPolicy{
		FirstDelay:  time.Nanosecond,
		MaxDelay:    365 * 24 * time.Hour,
		Factor:      99,
		ResetPeriod: 365 * 24 * time.Hour,
		MaxFailures: 999,
	})
	if err != nil {
		t.Fatal(err)
	}
	if got.FirstDelay != MinRecoveryDelay || got.MaxDelay != MaxRecoveryDelay ||
		got.Factor != MaxRecoveryFactor || got.ResetPeriod != MaxRecoveryResetPeriod ||
		got.MaxFailures != MaxRecoveryFailures {
		t.Fatalf("caps not applied: %+v", got)
	}
	if err := ValidateRecoveryPolicy(got); err != nil {
		t.Fatalf("normalized policy failed validation: %v", err)
	}
}

func TestNormalizeRecoveryPolicyRejectsNegativeValues(t *testing.T) {
	negatives := []RecoveryPolicy{
		{FirstDelay: -time.Second},
		{MaxDelay: -time.Second},
		{ResetPeriod: -time.Hour},
		{Factor: -1},
		{MaxFailures: -1},
	}
	for _, p := range negatives {
		if _, err := NormalizeRecoveryPolicy(p); err == nil {
			t.Fatalf("accepted negative policy: %+v", p)
		}
	}
}

func TestRecoveryPlanIsAlwaysBounded(t *testing.T) {
	policies := []RecoveryPolicy{
		DefaultRecoveryPolicy(),
		{FirstDelay: time.Second, MaxDelay: time.Nanosecond, Factor: 1, ResetPeriod: time.Hour, MaxFailures: MaxRecoveryFailures},
		{FirstDelay: 4 * time.Minute, MaxDelay: 5 * time.Minute, Factor: 5, ResetPeriod: 2 * time.Hour, MaxFailures: 8},
		{FirstDelay: MaxRecoveryDelay, MaxDelay: MaxRecoveryDelay, Factor: 1, ResetPeriod: 48 * time.Hour, MaxFailures: 2},
	}
	for _, p := range policies {
		plan, err := p.Plan()
		if err != nil {
			t.Fatalf("Plan(%+v) error = %v", p, err)
		}
		if len(plan.Actions) > MaxRecoveryFailures+1 || len(plan.Actions) < 2 {
			t.Fatalf("Plan(%+v) action count = %d", p, len(plan.Actions))
		}
		if last := plan.Actions[len(plan.Actions)-1]; last.Type != ActionNoAction {
			t.Fatalf("Plan(%+v) must end with NoAction, got %+v", p, last)
		}
		if plan.ResetPeriod < MinRecoveryResetPeriod || plan.ResetPeriod > MaxRecoveryResetPeriod {
			t.Fatalf("Plan(%+v) reset period out of bounds: %v", p, plan.ResetPeriod)
		}
		prev := time.Duration(0)
		for _, action := range plan.Actions[:len(plan.Actions)-1] {
			if action.Type != ActionRestart || action.Delay < prev || action.Delay > MaxRecoveryDelay {
				t.Fatalf("Plan(%+v) invalid restart action %+v (prev=%v)", p, action, prev)
			}
			prev = action.Delay
		}
	}
}

func TestRecoveryPolicyFromEnv(t *testing.T) {
	lookup := func(string) string { return "" }
	p, err := RecoveryPolicyFromEnv(lookup)
	if err != nil || p != DefaultRecoveryPolicy() {
		t.Fatalf("empty env = %+v, err=%v", p, err)
	}

	values := map[string]string{
		"ZFVOICE_SCM_RECOVERY_FIRST_DELAY":  "5s",
		"ZFVOICE_SCM_RECOVERY_MAX_DELAY":    "40s",
		"ZFVOICE_SCM_RECOVERY_FACTOR":       "2",
		"ZFVOICE_SCM_RECOVERY_RESET_PERIOD": "12h",
		"ZFVOICE_SCM_RECOVERY_MAX_FAILURES": "4",
	}
	p, err = RecoveryPolicyFromEnv(func(k string) string { return values[k] })
	if err != nil {
		t.Fatal(err)
	}
	plan, err := p.Plan()
	if err != nil {
		t.Fatal(err)
	}
	wantDelays := []time.Duration{5 * time.Second, 10 * time.Second, 20 * time.Second, 40 * time.Second}
	for i, want := range wantDelays {
		if plan.Actions[i].Delay != want {
			t.Fatalf("delay[%d] = %v, want %v", i, plan.Actions[i].Delay, want)
		}
	}
	if plan.ResetPeriod != 12*time.Hour || len(plan.Actions) != 5 || plan.Actions[4].Type != ActionNoAction {
		t.Fatalf("unexpected plan: %+v", plan)
	}

	invalid := []map[string]string{
		{"ZFVOICE_SCM_RECOVERY_FIRST_DELAY": "not-a-duration"},
		{"ZFVOICE_SCM_RECOVERY_MAX_DELAY": "abc"},
		{"ZFVOICE_SCM_RECOVERY_FACTOR": "two"},
		{"ZFVOICE_SCM_RECOVERY_RESET_PERIOD": "1day"},
		{"ZFVOICE_SCM_RECOVERY_MAX_FAILURES": "-2"},
	}
	for _, env := range invalid {
		if _, err := RecoveryPolicyFromEnv(func(k string) string { return env[k] }); err == nil {
			t.Fatalf("accepted invalid env %+v", env)
		}
	}
}

func TestRecoveryPlanSummaryContainsOnlySafeFields(t *testing.T) {
	plan, err := DefaultRecoveryPolicy().Plan()
	if err != nil {
		t.Fatal(err)
	}
	summary := FormatEventMessage(plan.Summary()...)
	if strings.Contains(summary, "https://") || strings.Contains(summary, "token") {
		t.Fatalf("summary contains unsafe content: %q", summary)
	}
	if !strings.Contains(summary, "max_retries=3") || !strings.Contains(summary, "reset_hours=24") {
		t.Fatalf("summary missing expected metrics: %q", summary)
	}
}

func TestRecoveryBudgetBoundaryIsDistinctFromLiveKitSupervisor(t *testing.T) {
	plan, err := DefaultRecoveryPolicy().Plan()
	if err != nil {
		t.Fatal(err)
	}
	scmRestarts := 0
	for _, action := range plan.Actions {
		if action.Type == ActionRestart {
			scmRestarts++
		}
	}
	lk := livekit.DefaultRestartPolicy()
	if scmRestarts != 3 || lk.MaxRestarts != 5 {
		t.Fatalf("expected independent budgets SCM=%d LiveKit=%d", scmRestarts, lk.MaxRestarts)
	}
	if lk.BaseDelay >= plan.Actions[0].Delay {
		t.Fatal("LiveKit child backoff should be shorter than SCM process restart delay")
	}
}
