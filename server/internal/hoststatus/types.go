// Package hoststatus defines the management-facing host and LiveKit status
// contract. All data is non-secret and intended to be returned only through the
// authenticated local management IPC channel.
package hoststatus

import "context"

const (
	// SchemaVersion is the JSON schema version of StatusSnapshot.
	SchemaVersion = 1

	// ActionHostStatus returns the full five-dimension StatusSnapshot.
	ActionHostStatus = "host.status"
	// ActionLiveKitStatus returns the LiveKit process and health snapshot.
	ActionLiveKitStatus = "livekit.status"
)

// Management status values: Go management API liveness only.
const (
	ManagementStateRunning = "running"
)

// LiveKit process lifecycle states. Process liveness is independent from
// health readiness: a process can be running while health is unhealthy.
const (
	ProcessStateStopped    = "stopped"
	ProcessStateStarting   = "starting"
	ProcessStateRunning    = "running"
	ProcessStateRestarting = "restarting"
	ProcessStateFailed     = "failed"
)

// LiveKit health probe states.
const (
	HealthStateUnknown   = "unknown"
	HealthStateChecking  = "checking"
	HealthStateHealthy   = "healthy"
	HealthStateUnhealthy = "unhealthy"
	HealthStateTimeout   = "timeout"
)

// Server registration states on the external control plane.
const (
	RegistrationStateUnconfigured = "unconfigured"
	RegistrationStateRegistering  = "registering"
	RegistrationStateRegistered   = "registered"
	RegistrationStateFailed       = "failed"
)

// Public reachability states. Public reachability is never inferred from local
// loopback health checks.
const (
	ReachabilityStateUnverified  = "unverified"
	ReachabilityStateChecking    = "checking"
	ReachabilityStateReachable   = "reachable"
	ReachabilityStateUnreachable = "unreachable"
)

// ManagementStatus describes the Go management API process itself.
type ManagementStatus struct {
	OK              bool   `json:"ok"`
	State           string `json:"state"`
	Version         string `json:"version"`
	ServiceMode     string `json:"service_mode"`
	ProtocolVersion int    `json:"protocol_version"`
	UptimeSeconds   int64  `json:"uptime_seconds"`
}

// LiveKitProcessStatus describes the supervised child process state only.
type LiveKitProcessStatus struct {
	State        string `json:"state"`
	Running      bool   `json:"running"`
	PID          int    `json:"pid"`
	StartedAt    string `json:"started_at,omitempty"`
	RestartCount int    `json:"restart_count"`
	MaxRestarts  int    `json:"max_restarts"`
	LastExitAt   string `json:"last_exit_at,omitempty"`
	LastError    string `json:"last_error,omitempty"`
}

// LiveKitHealthStatus describes the most recent LiveKit readiness probe.
type LiveKitHealthStatus struct {
	State               string `json:"state"`
	Ready               bool   `json:"ready"`
	LastCheckedAt       string `json:"last_checked_at,omitempty"`
	LatencyMillis       int64  `json:"latency_ms,omitempty"`
	ConsecutiveFailures int    `json:"consecutive_failures"`
	LastError           string `json:"last_error,omitempty"`
}

// LiveKitStatus separates process liveness from health readiness.
type LiveKitStatus struct {
	// Managed is true when a LiveKit supervisor in this Go process manages LiveKit.
	// It is false in console/dev modes that only expose the management API.
	Managed bool                 `json:"managed"`
	Detail  string               `json:"detail,omitempty"`
	Process LiveKitProcessStatus `json:"process"`
	Health  LiveKitHealthStatus  `json:"health"`
}

// RegistrationStatus describes whether the host is registered on the control
// plane. When the control plane integration is not configured, State is
// "unconfigured" and Registered is false with a readable Reason.
type RegistrationStatus struct {
	State      string `json:"state"`
	Registered bool   `json:"registered"`
	ServerID   string `json:"server_id,omitempty"`
	Reason     string `json:"reason,omitempty"`
}

// PublicReachabilityStatus describes externally observed reachability of the
// server's public endpoint. Unverified is the default until a check succeeds or
// fails; local LiveKit health never implies public reachability.
type PublicReachabilityStatus struct {
	State     string `json:"state"`
	Reachable bool   `json:"reachable"`
	CheckedAt string `json:"checked_at,omitempty"`
	Target    string `json:"target,omitempty"` // scheme://host:port only, never credentials or query
	Reason    string `json:"reason,omitempty"`
}

// StatusSnapshot is the five-dimension status response returned by host.status.
type StatusSnapshot struct {
	SchemaVersion      int                      `json:"schema_version"`
	Timestamp          string                   `json:"timestamp"`
	Management         ManagementStatus         `json:"management"`
	LiveKit            LiveKitStatus            `json:"livekit"`
	Registration       RegistrationStatus       `json:"registration"`
	PublicReachability PublicReachabilityStatus `json:"public_reachability"`
}

// SnapshotProvider produces a consistent point-in-time status snapshot.
// Implementations must be safe for concurrent use and honor ctx cancellation.
type SnapshotProvider interface {
	Snapshot(ctx context.Context) StatusSnapshot
}

// SnapshotProviderFunc adapts a function to SnapshotProvider.
type SnapshotProviderFunc func(ctx context.Context) StatusSnapshot

// Snapshot implements SnapshotProvider.
func (f SnapshotProviderFunc) Snapshot(ctx context.Context) StatusSnapshot {
	return f(ctx)
}

// LiveKitStatusSource supplies LiveKit process and health state to an aggregator.
type LiveKitStatusSource interface {
	LiveKitStatus() LiveKitStatus
}

// UnconfiguredRegistrationStatus is the honest default before any Cloudflare
// Worker control-plane registration client is configured (B-03 / C-01).
func UnconfiguredRegistrationStatus() RegistrationStatus {
	return RegistrationStatus{
		State:      RegistrationStateUnconfigured,
		Registered: false,
		Reason:     "server registration on the control plane is not configured on this host",
	}
}

// UnverifiedPublicReachabilityStatus is the honest default when no public
// endpoint check has run; it never claims reachability from loopback health.
func UnverifiedPublicReachabilityStatus(reason string) PublicReachabilityStatus {
	if reason == "" {
		reason = "no public endpoint check has been performed"
	}
	return PublicReachabilityStatus{
		State:     ReachabilityStateUnverified,
		Reachable: false,
		Reason:    reason,
	}
}

// UnmanagedLiveKitStatus describes a process that does not supervise LiveKit.
func UnmanagedLiveKitStatus(detail string) LiveKitStatus {
	if detail == "" {
		detail = "LiveKit supervision is not active in this process"
	}
	return LiveKitStatus{
		Managed: false,
		Detail:  detail,
		Process: LiveKitProcessStatus{State: ProcessStateStopped, Running: false, PID: 0},
		Health:  LiveKitHealthStatus{State: HealthStateUnknown, Ready: false},
	}
}
