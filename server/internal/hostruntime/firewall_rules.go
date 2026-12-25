package hostruntime

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
)

// The firewall rule model is AUDIT ONLY. It never calls netsh, modifies the
// Windows Firewall, or touches the registry. Applying rules requires the
// version-specific engineering verification described in
// docs/LIVEKIT_HOSTING.md plus an installer rollback design (A-03 remaining).
const (
	FirewallManifestSchemaVersion = 1
	FirewallSourceDocument        = "docs/LIVEKIT_HOSTING.md"
	FirewallVerificationNote      = "LiveKit 端口需按实际版本工程验证（docs/LIVEKIT_HOSTING.md：配置值以 LiveKit 官方 v1.14.1 配置样例和自托管文档为准；实际生成配置前仍需在目标 Windows 主机上做端到端验证）。本清单仅用于审计与评审，不得据此直接修改系统防火墙。"
)

var ErrFirewallApplyNotPermitted = errors.New("firewall rule application is not implemented: rules are audit-only and require version-specific engineering verification")

// FirewallRule describes one candidate inbound firewall rule with an explicit
// purpose, remote scope, documentation basis, and verification status.
type FirewallRule struct {
	ID                          string
	Purpose                     string
	Protocol                    string // "TCP" or "UDP"
	Direction                   string // "inbound"
	PortStart                   uint16
	PortEnd                     uint16
	RemoteScope                 string
	Description                 string
	Basis                       string
	RequiresVersionVerification bool
	ApplyAllowed                bool // always false in the current baseline
}

// FirewallExclusion records a port or channel that must NOT be opened.
type FirewallExclusion struct {
	ID      string
	Purpose string
	Reason  string
}

type FirewallManifest struct {
	SchemaVersion    int
	SourceDocument   string
	VerificationNote string
	Rules            []FirewallRule
	Exclusions       []FirewallExclusion
}

type FirewallConflict struct {
	Kind     string
	FirstID  string
	SecondID string
	Detail   string
}

// DefaultFirewallManifest returns the auditable minimal-privilege candidate
// list derived from docs/LIVEKIT_HOSTING.md. Every LiveKit port is explicitly
// marked as requiring version-specific engineering verification and is not
// authorized for application.
func DefaultFirewallManifest() FirewallManifest {
	return FirewallManifest{
		SchemaVersion:    FirewallManifestSchemaVersion,
		SourceDocument:   FirewallSourceDocument,
		VerificationNote: FirewallVerificationNote,
		Rules: []FirewallRule{
			{
				ID:                          "livekit-api-tcp",
				Purpose:                     "LiveKit API / WebSocket signaling behind a TLS reverse proxy",
				Protocol:                    "TCP",
				Direction:                   "inbound",
				PortStart:                   7880,
				PortEnd:                     7880,
				RemoteScope:                 "internal TLS reverse proxy only; plaintext API must not be published to the Internet",
				Description:                 "Candidate rule for the internal API port; actual listener and proxy topology must be verified for the selected LiveKit version.",
				Basis:                       "docs/LIVEKIT_HOSTING.md#网络端口：TCP 7880 仅内网监听，由 TLS 反向代理对外提供 WSS；需按实际版本工程验证",
				RequiresVersionVerification: true,
				ApplyAllowed:                false,
			},
			{
				ID:                          "livekit-media-udp",
				Purpose:                     "WebRTC ICE direct UDP media (preferred transport)",
				Protocol:                    "UDP",
				Direction:                   "inbound",
				PortStart:                   50000,
				PortEnd:                     60000,
				RemoteScope:                 "public clients (direct UDP media; no TURN)",
				Description:                 "Candidate UDP media range from the LiveKit v1.14.1 documentation; final port range must be verified on the target Windows host.",
				Basis:                       "docs/LIVEKIT_HOSTING.md#网络端口：UDP 50000–60000 默认 UDP 媒体端口范围；需按实际版本工程验证",
				RequiresVersionVerification: true,
				ApplyAllowed:                false,
			},
			{
				ID:                          "livekit-ice-tcp-fallback",
				Purpose:                     "WebRTC ICE/TCP fallback when UDP is unavailable",
				Protocol:                    "TCP",
				Direction:                   "inbound",
				PortStart:                   7881,
				PortEnd:                     7881,
				RemoteScope:                 "public clients (ICE/TCP fallback; direct to host, not behind HTTP TLS proxy)",
				Description:                 "Candidate TCP fallback port; cannot be placed behind an HTTP load balancer or TLS termination proxy.",
				Basis:                       "docs/LIVEKIT_HOSTING.md#网络端口：TCP 7881 公网入站并直接到达主机；需按实际版本工程验证",
				RequiresVersionVerification: true,
				ApplyAllowed:                false,
			},
		},
		Exclusions: []FirewallExclusion{
			{
				ID:      "loopback-health-http",
				Purpose: "Loopback HTTP /healthz and /readyz",
				Reason:  "HTTP binds 127.0.0.1 only; no inbound firewall rule is created and no management operation is exposed over HTTP (ADR-0001).",
			},
			{
				ID:      "protected-management-ipc",
				Purpose: "Windows Named Pipe management IPC",
				Reason:  "Protected DACL plus token verification; no TCP port and no firewall rule (ADR-0001).",
			},
			{
				ID:      "turn-ports",
				Purpose: "TURN relay",
				Reason:  "TURN is explicitly disabled in the current product design; never generate TURN allow rules.",
			},
			{
				ID:      "http-status-routes",
				Purpose: "HTTP /status or /livekit management routes",
				Reason:  "HTTP only serves /healthz and /readyz; all other status paths return 404 (ADR-0002).",
			},
		},
	}
}

// DetectFirewallConflicts reports duplicate IDs and overlapping port ranges
// for the same protocol and direction.
func DetectFirewallConflicts(rules []FirewallRule) []FirewallConflict {
	var conflicts []FirewallConflict
	for i := 0; i < len(rules); i++ {
		for j := i + 1; j < len(rules); j++ {
			a, b := rules[i], rules[j]
			if a.ID == b.ID {
				conflicts = append(conflicts, FirewallConflict{
					Kind: "duplicate-id", FirstID: a.ID, SecondID: b.ID,
					Detail: "firewall rule identifiers must be unique",
				})
			}
			if a.Protocol == b.Protocol && a.Direction == b.Direction &&
				a.PortStart <= b.PortEnd && b.PortStart <= a.PortEnd {
				conflicts = append(conflicts, FirewallConflict{
					Kind: "port-overlap", FirstID: a.ID, SecondID: b.ID,
					Detail: fmt.Sprintf("%s %s ranges %d-%d and %d-%d overlap",
						a.Protocol, a.Direction, a.PortStart, a.PortEnd, b.PortStart, b.PortEnd),
				})
			}
		}
	}
	return conflicts
}

// ValidateManifest checks the manifest's provenance, bounds, least-privilege
// invariants, verification markers, and internal conflicts.
func ValidateManifest(m FirewallManifest) error {
	var problems []string
	if m.SchemaVersion != FirewallManifestSchemaVersion {
		problems = append(problems, fmt.Sprintf("unsupported schema version %d", m.SchemaVersion))
	}
	if m.SourceDocument != FirewallSourceDocument {
		problems = append(problems, "source document must reference "+FirewallSourceDocument)
	}
	if !strings.Contains(m.VerificationNote, "需按实际版本工程验证") {
		problems = append(problems, "verification note must state that LiveKit ports require version-specific engineering verification")
	}
	if len(m.Rules) == 0 {
		problems = append(problems, "rule list must not be empty")
	}
	for _, r := range m.Rules {
		if !isSafeRuleID(r.ID) {
			problems = append(problems, "invalid rule identifier "+r.ID)
		}
		if r.Purpose == "" || r.Description == "" || r.RemoteScope == "" || r.Basis == "" {
			problems = append(problems, "rule "+r.ID+" must document purpose, description, remote scope and basis")
		}
		if r.Protocol != "TCP" && r.Protocol != "UDP" {
			problems = append(problems, "rule "+r.ID+" has unsupported protocol "+r.Protocol)
		}
		if r.Direction != "inbound" {
			problems = append(problems, "rule "+r.ID+" must be inbound")
		}
		if r.PortStart == 0 || r.PortEnd < r.PortStart {
			problems = append(problems, "rule "+r.ID+" has invalid port range")
		}
		if isTurnPortRange(r.PortStart, r.PortEnd) {
			problems = append(problems, "rule "+r.ID+" opens a TURN port, which is disabled by product design")
		}
		if r.Protocol == "TCP" && r.PortStart <= 7880 && r.PortEnd >= 7880 {
			public := strings.Contains(strings.ToLower(r.RemoteScope), "public") ||
				strings.Contains(strings.ToLower(r.RemoteScope), "any")
			internal := strings.Contains(strings.ToLower(r.RemoteScope), "internal") ||
				strings.Contains(strings.ToLower(r.RemoteScope), "reverse proxy")
			if public || !internal {
				problems = append(problems, "rule "+r.ID+" must not publish plaintext LiveKit API TCP 7880 to the public Internet")
			}
		}
		if strings.HasPrefix(r.ID, "livekit-") {
			if !r.RequiresVersionVerification || !strings.Contains(r.Basis, FirewallSourceDocument) || !strings.Contains(r.Basis, "需按实际版本工程验证") {
				problems = append(problems, "LiveKit rule "+r.ID+" must cite version-specific engineering verification in "+FirewallSourceDocument)
			}
		}
		if r.ApplyAllowed {
			problems = append(problems, "rule "+r.ID+" is not authorized for application before engineering verification")
		}
	}
	for _, conflict := range DetectFirewallConflicts(m.Rules) {
		problems = append(problems, conflict.Kind+": "+conflict.FirstID+" vs "+conflict.SecondID+": "+conflict.Detail)
	}
	if len(problems) > 0 {
		return errors.New("invalid firewall manifest: " + strings.Join(problems, "; "))
	}
	return nil
}

// RenderFirewallAuditReport produces a deterministic, human-auditable summary
// of the candidate rules and explicit exclusions.
func RenderFirewallAuditReport(m FirewallManifest) string {
	var b strings.Builder
	b.WriteString("ZFVoice firewall rule manifest (AUDIT ONLY, not applied)\n")
	b.WriteString("schema_version=" + strconv.Itoa(m.SchemaVersion) + "\n")
	b.WriteString("source=" + m.SourceDocument + "\n")
	b.WriteString("verification=" + m.VerificationNote + "\n")
	for _, r := range m.Rules {
		fmt.Fprintf(&b, "rule id=%s protocol=%s direction=%s ports=%d-%d remote=%s verification_required=%t apply_allowed=%t purpose=%s basis=%s\n",
			r.ID, r.Protocol, r.Direction, r.PortStart, r.PortEnd, r.RemoteScope,
			r.RequiresVersionVerification, r.ApplyAllowed, r.Purpose, r.Basis)
	}
	for _, e := range m.Exclusions {
		fmt.Fprintf(&b, "exclusion id=%s purpose=%s reason=%s\n", e.ID, e.Purpose, e.Reason)
	}
	return b.String()
}

// ApplyFirewallRules deliberately refuses to modify the system firewall. It
// exists as an explicit guard so future integration cannot bypass the
// version-verification and rollback requirements by accident.
func ApplyFirewallRules(_ FirewallManifest) error {
	return ErrFirewallApplyNotPermitted
}

func isSafeRuleID(id string) bool {
	if len(id) < 1 || len(id) > 64 {
		return false
	}
	for _, r := range id {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' {
			continue
		}
		return false
	}
	return true
}

func isTurnPortRange(start, end uint16) bool {
	for _, port := range []uint16{3478, 3479, 3480, 5349, 5350, 5351} {
		if start <= port && port <= end {
			return true
		}
	}
	return false
}
