package hostruntime

import (
	"errors"
	"strings"
	"testing"
)

func TestDefaultFirewallManifestIsValidAndAuditOnly(t *testing.T) {
	m := DefaultFirewallManifest()
	if err := ValidateManifest(m); err != nil {
		t.Fatalf("default manifest invalid: %v", err)
	}
	if m.SourceDocument != FirewallSourceDocument || !strings.Contains(m.VerificationNote, "需按实际版本工程验证") {
		t.Fatalf("manifest missing required provenance: %+v", m)
	}
	if len(m.Rules) != 3 || len(m.Exclusions) < 3 {
		t.Fatalf("unexpected rule/exclusion counts: %d/%d", len(m.Rules), len(m.Exclusions))
	}
	for _, r := range m.Rules {
		if !r.RequiresVersionVerification || r.ApplyAllowed {
			t.Fatalf("rule %s must remain unverified and non-applicable: %+v", r.ID, r)
		}
		if !strings.Contains(r.Basis, "需按实际版本工程验证") {
			t.Fatalf("rule %s must cite version verification conclusion: %+v", r.ID, r)
		}
	}
	if err := ApplyFirewallRules(m); !errors.Is(err, ErrFirewallApplyNotPermitted) {
		t.Fatalf("ApplyFirewallRules must refuse OS mutation, got %v", err)
	}
}

func TestRenderFirewallAuditReportContainsProvenance(t *testing.T) {
	report := RenderFirewallAuditReport(DefaultFirewallManifest())
	for _, required := range []string{
		"AUDIT ONLY", FirewallSourceDocument, "需按实际版本工程验证",
		"livekit-api-tcp", "livekit-media-udp", "livekit-ice-tcp-fallback",
		"turn-ports", "apply_allowed=false",
	} {
		if !strings.Contains(report, required) {
			t.Fatalf("audit report missing %q:\n%s", required, report)
		}
	}
}

func TestValidateManifestRejectsTURNRule(t *testing.T) {
	m := DefaultFirewallManifest()
	m.Rules = append(m.Rules, FirewallRule{
		ID: "turn-relay", Purpose: "TURN", Protocol: "UDP", Direction: "inbound",
		PortStart: 3478, PortEnd: 3478, RemoteScope: "public",
		Description: "disabled", Basis: "docs/LIVEKIT_HOSTING.md#网络端口：TURN 不启用；需按实际版本工程验证",
		RequiresVersionVerification: true,
	})
	if err := ValidateManifest(m); err == nil || !strings.Contains(err.Error(), "TURN") {
		t.Fatalf("expected TURN rejection, got %v", err)
	}
}

func TestValidateManifestRejectsPublicAPI7880(t *testing.T) {
	m := DefaultFirewallManifest()
	m.Rules[0].RemoteScope = "public clients"
	if err := ValidateManifest(m); err == nil || !strings.Contains(err.Error(), "7880") {
		t.Fatalf("expected plaintext API rejection, got %v", err)
	}
}

func TestValidateManifestRejectsMissingVerificationOrApplyAllowed(t *testing.T) {
	m := DefaultFirewallManifest()
	m.Rules[1].RequiresVersionVerification = false
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted LiveKit rule without verification flag")
	}

	m = DefaultFirewallManifest()
	m.Rules[1].Basis = "guess"
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted LiveKit rule without documentation basis")
	}

	m = DefaultFirewallManifest()
	m.Rules[1].ApplyAllowed = true
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted rule marked apply_allowed before verification")
	}

	m = DefaultFirewallManifest()
	m.VerificationNote = "apply everything"
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted manifest without verification note")
	}

	m = DefaultFirewallManifest()
	m.SourceDocument = "some-random-doc.md"
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted manifest with wrong source document")
	}
}

func TestValidateManifestRejectsInvalidPortsProtocolAndDescription(t *testing.T) {
	m := DefaultFirewallManifest()
	m.Rules[1].PortStart = 0
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted port 0")
	}

	m = DefaultFirewallManifest()
	m.Rules[1].PortStart, m.Rules[1].PortEnd = 60000, 50000
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted inverted port range")
	}

	m = DefaultFirewallManifest()
	m.Rules[1].Protocol = "SCTP"
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted unsupported protocol")
	}

	m = DefaultFirewallManifest()
	m.Rules[1].RemoteScope = ""
	if err := ValidateManifest(m); err == nil {
		t.Fatal("accepted empty remote scope")
	}
}

func TestDetectFirewallConflicts(t *testing.T) {
	if conflicts := DetectFirewallConflicts(DefaultFirewallManifest().Rules); len(conflicts) != 0 {
		t.Fatalf("default manifest has conflicts: %+v", conflicts)
	}
	rules := append(DefaultFirewallManifest().Rules, FirewallRule{
		ID: "livekit-media-udp-overlap", Protocol: "UDP", Direction: "inbound",
		PortStart: 50500, PortEnd: 61000,
	}, FirewallRule{
		ID: "livekit-media-udp", Protocol: "UDP", Direction: "inbound",
		PortStart: 51000, PortEnd: 51001,
	})
	conflicts := DetectFirewallConflicts(rules)
	if len(conflicts) < 2 {
		t.Fatalf("expected duplicate-id and port-overlap conflicts, got %+v", conflicts)
	}
	kinds := map[string]bool{}
	for _, c := range conflicts {
		kinds[c.Kind] = true
	}
	if !kinds["duplicate-id"] || !kinds["port-overlap"] {
		t.Fatalf("missing conflict kinds: %+v", conflicts)
	}

	// Same numeric port on different protocols is not a conflict.
	noConflict := []FirewallRule{
		{ID: "a", Protocol: "TCP", Direction: "inbound", PortStart: 7881, PortEnd: 7881},
		{ID: "b", Protocol: "UDP", Direction: "inbound", PortStart: 7881, PortEnd: 7881},
	}
	if c := DetectFirewallConflicts(noConflict); len(c) != 0 {
		t.Fatalf("unexpected cross-protocol conflict: %+v", c)
	}
}
