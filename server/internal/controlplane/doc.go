// Package controlplane implements the Go host side of ZFVoice control-plane
// server registration and liveness reporting (contract v1, API_CONTRACT.md
// §2.3):
//
//	POST /v1/servers/register               EnrollmentBearer, Idempotency-Key required
//	POST /v1/servers/{serverId}/heartbeat   HostBearer, Idempotency-Key not required
//
// The package is self-contained (standard library only) and is not wired into
// hostruntime or cmd in this change. It reports state through the existing
// hoststatus.RegistrationStatus model so future wiring can publish it via the
// host.status IPC action.
//
// # Public API
//
//   - Client, ClientOptions, NewClient: HTTP client for the two endpoints.
//   - (*Client).Enroll: one enrollment attempt against /v1/servers/register.
//   - (*Client).Heartbeat: one heartbeat against /v1/servers/{serverId}/heartbeat.
//   - APIError, TransportError, ProtocolError and sentinel errors
//     (ErrInsecureBaseURL, ErrInvalidArgument, ErrAlreadyRunning); use
//     errors.As / errors.Is to classify failures.
//   - Credentials, CredentialStore, MemoryCredentialStore: host credential
//     storage abstraction (in-memory implementation only).
//   - Manager, ManagerConfig, NewManager, (*Manager).Run, (*Manager).Status,
//     (*Manager).ServerID: registration + heartbeat loop.
//   - HealthSource, HealthSourceFunc, HealthSnapshot: local media/usage state
//     reported in heartbeats.
//   - StatusStore: destination for hoststatus.RegistrationStatus updates
//     (satisfied by *hoststatus.MemoryRegistrationStore).
//
// # Transport and security rules
//
// Production base URLs must be https. Plain http is rejected unless the caller
// explicitly sets ClientOptions.AllowInsecureLoopback, which accepts only
// loopback hosts (127.0.0.0/8, ::1, localhost) and exists solely for
// httptest-based tests. Redirects are never followed, even when the caller
// injects its own http.Client: the client is shallow-copied, its CheckRedirect
// is replaced, and any 3xx response becomes an APIError with code
// "redirect_not_allowed", so Authorization can never be forwarded to another
// location. Request bodies are encoded from fixed structs containing only the
// contract fields; response bodies are size-limited to 1 MiB. Tokens, request
// headers and response bodies are never included in errors or logs; server
// error messages are scrubbed of the bearer token in use, stripped of control
// characters and truncated to 512 bytes before being surfaced.
//
// # Manager lifecycle
//
//   - Credential precedence: ManagerConfig.ServerID+HostToken, then the
//     CredentialStore, then a one-time EnrollmentToken. If none are present the
//     manager stays in hoststatus.RegistrationStateUnconfigured, performs no
//     network I/O and blocks until ctx is cancelled.
//   - Enrollment: the manager reports "registering", calls Enroll, persists the
//     returned credentials through CredentialStore and reports "registered".
//     Enrollment is bounded to ManagerConfig.MaxEnrollAttempts (default 3, max
//     5) because the enrollment token is single-use: only transport errors,
//     408/429 and 5xx responses are retried (a token already consumed by an
//     earlier attempt yields 409 conflict on the next attempt, which stops at
//     once); 401/expired/403/409/400/426 responses stop immediately and report
//     "failed" without retry.
//   - Heartbeat: the first heartbeat happens immediately. Success reports
//     "registered" with the serverId. A positive response nextHeartbeatSeconds
//     overrides the cadence, clamped to [MinHeartbeatInterval,
//     MaxHeartbeatInterval] (5 s..300 s, default 30 s); zero/absent keeps the
//     current interval. Transport errors, 408/429 and 5xx failures report
//     "failed" (never "registered") and retry with exponential backoff plus
//     jitter (0.5 s..60 s, honoring Retry-After for 429). 401/403/404/409/410
//     and other non-retryable statuses mean the host credential was rejected:
//     the manager reports "failed" and stops instead of pretending to be
//     registered. Heartbeats run sequentially in one goroutine, so they never
//     overlap; a second concurrent Run returns ErrAlreadyRunning.
//   - Run returns nil when ctx is cancelled (normal shutdown) and a non-nil
//     error only when it stops because of an unrecoverable failure (bounded
//     enrollment failure, rejected host credential, credential store failure).
//     Returned errors wrap the underlying *APIError or sentinel error and are
//     safe to log or report.
//   - If HealthSource is nil, the heartbeat reports livekitHealthy=false (the
//     control plane then records livekit_unhealthy); the manager never claims
//     healthy media on unknown state. Negative usage counters are omitted.
//
// # Known limitations (C-01 scope)
//
//   - CredentialStore ships only an in-memory implementation; secure at-rest
//     persistence (for example a DPAPI-protected file) is supplied by
//     hostruntime through the CredentialStore interface.
//   - The host does not rotate host tokens. Control-plane host tokens expire
//     after one hour; the manager does not pre-reject locally expired
//     credentials (the control plane is authoritative), and once a heartbeat
//     is rejected the manager reports "failed" and stops until new credentials
//     are provisioned.
//   - This package is not wired into hostruntime/cmd by itself; hostruntime
//     owns the process wiring.
package controlplane
