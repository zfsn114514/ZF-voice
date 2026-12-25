package controlplane

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/hoststatus"
)

const (
	// DefaultHeartbeatInterval matches the control plane's advertised 30 s
	// cadence (control-plane/worker/src/routes/servers.js HEARTBEAT_INTERVAL_SECONDS).
	DefaultHeartbeatInterval = 30 * time.Second
	// MinHeartbeatInterval and MaxHeartbeatInterval bound the cadence accepted
	// from configuration and from the server's nextHeartbeatSeconds, so a bad
	// response cannot trigger a request storm or let the 90 s heartbeat TTL lapse.
	MinHeartbeatInterval = 5 * time.Second
	MaxHeartbeatInterval = 300 * time.Second

	// defaultMinBackoff and defaultMaxBackoff bound the exponential backoff used
	// for retryable enrollment and heartbeat failures (equal jitter keeps each
	// wait between half the computed delay and the computed delay).
	defaultMinBackoff = 1 * time.Second
	defaultMaxBackoff = 60 * time.Second
	// defaultMaxEnrollAttempts bounds enrollment because the one-time token is
	// consumed on first use; a retry after consumption returns 409 conflict.
	defaultMaxEnrollAttempts = 3
	maxEnrollAttemptsLimit   = 5
	// credentialSaveTimeout bounds a CredentialStore.Save that runs while the
	// caller's context is already being cancelled, so a freshly issued host
	// token is not lost on shutdown.
	credentialSaveTimeout = 30 * time.Second

	reasonRegisteringEnroll = "registering host with the control plane"
	reasonVerifyingCreds    = "verifying existing host credentials with the control plane"
)

// HealthSnapshot is the local state reported in a heartbeat. A nil counter is
// omitted from the request; negative counters are treated as nil.
type HealthSnapshot struct {
	// LivekitHealthy reports verified LiveKit media readiness. Unknown state
	// must be reported as false, never as healthy.
	LivekitHealthy bool
	// OnlineUsers maps to the optional heartbeat field onlineUsers.
	OnlineUsers *int
	// ActiveRooms maps to the optional heartbeat field activeRooms.
	ActiveRooms *int
}

// HealthSource supplies local media health and usage counters for heartbeats.
// Implementations must be safe for concurrent use and should honor ctx
// cancellation.
type HealthSource interface {
	Health(ctx context.Context) HealthSnapshot
}

// HealthSourceFunc adapts a function to HealthSource.
type HealthSourceFunc func(ctx context.Context) HealthSnapshot

// Health implements HealthSource.
func (f HealthSourceFunc) Health(ctx context.Context) HealthSnapshot { return f(ctx) }

// StatusStore receives every registration status transition. It is satisfied
// by *hoststatus.MemoryRegistrationStore and can be wired into
// hoststatus.AggregatorConfig.Registration.
type StatusStore interface {
	Set(status hoststatus.RegistrationStatus)
}

// ManagerConfig configures a Manager. All fields except Client are optional.
type ManagerConfig struct {
	// Client is the control-plane client. Required.
	Client *Client
	// ServerID and HostToken are optional pre-provisioned host credentials.
	// Configure either both or neither; when set they take precedence over
	// CredentialStore and EnrollmentToken.
	ServerID  string
	HostToken string
	// EnrollmentToken is the one-time token from POST /v1/servers. It is used
	// only when no configured or stored host credentials exist.
	EnrollmentToken string
	// LiveKitURL (wss://...) is sent with enrollment; required when enrolling.
	LiveKitURL string
	// PublicHost is optionally sent with enrollment.
	PublicHost string
	// HealthSource supplies heartbeat health/usage. When nil, heartbeats report
	// livekitHealthy=false with no usage counters.
	HealthSource HealthSource
	// StatusStore receives registration status transitions. Optional.
	StatusStore StatusStore
	// CredentialStore persists credentials after enrollment and is consulted at
	// startup. When nil an in-memory store is used.
	CredentialStore CredentialStore
	// HeartbeatInterval is the fallback heartbeat cadence (default 30 s),
	// clamped to [MinHeartbeatInterval, MaxHeartbeatInterval]. A positive
	// nextHeartbeatSeconds from the server overrides it, clamped to the same
	// bounds.
	HeartbeatInterval time.Duration
	// MaxEnrollAttempts bounds enrollment attempts (default 3, clamped to 1..5).
	MaxEnrollAttempts int
	// Now supplies the current time (heartbeat serverTime). Defaults to time.Now.
	Now func() time.Time
	// Wait blocks for d or until ctx is done. Defaults to a timer-based wait.
	// Tests inject it to make backoff and intervals deterministic.
	Wait func(ctx context.Context, d time.Duration) error
	// Rand supplies randomness for backoff jitter. Defaults to crypto/rand.Reader.
	Rand io.Reader
	// Logger receives lifecycle logs. Token values, Authorization headers and
	// request bodies are never logged. Nil discards logs.
	Logger *slog.Logger
}

// Manager owns host enrollment and the heartbeat loop. It reports progress
// through hoststatus.RegistrationStatus. A Manager may be run again after Run
// returns; each Run claims the manager exclusively.
type Manager struct {
	cfg    ManagerConfig
	client *Client
	store  CredentialStore
	health HealthSource
	logger *slog.Logger
	now    func() time.Time
	wait   func(ctx context.Context, d time.Duration) error
	rand   io.Reader

	mu              sync.RWMutex
	status          hoststatus.RegistrationStatus
	creds           Credentials
	hasCreds        bool
	enrollmentToken string
	running         bool
}

// NewManager validates cfg and builds a Manager. The manager starts in the
// hoststatus "unconfigured" state until Run resolves credentials.
func NewManager(cfg ManagerConfig) (*Manager, error) {
	if cfg.Client == nil {
		return nil, errors.New("controlplane: manager requires a non-nil Client")
	}
	cfg.ServerID = strings.TrimSpace(cfg.ServerID)
	cfg.HostToken = strings.TrimSpace(cfg.HostToken)
	if (cfg.ServerID == "") != (cfg.HostToken == "") {
		return nil, errors.New("controlplane: ServerID and HostToken must be configured together")
	}
	cfg.EnrollmentToken = strings.TrimSpace(cfg.EnrollmentToken)
	cfg.LiveKitURL = strings.TrimSpace(cfg.LiveKitURL)
	cfg.PublicHost = strings.TrimSpace(cfg.PublicHost)

	if cfg.HeartbeatInterval <= 0 {
		cfg.HeartbeatInterval = DefaultHeartbeatInterval
	}
	cfg.HeartbeatInterval = clampHeartbeatInterval(cfg.HeartbeatInterval)
	if cfg.MaxEnrollAttempts <= 0 {
		cfg.MaxEnrollAttempts = defaultMaxEnrollAttempts
	}
	if cfg.MaxEnrollAttempts > maxEnrollAttemptsLimit {
		cfg.MaxEnrollAttempts = maxEnrollAttemptsLimit
	}

	now := cfg.Now
	if now == nil {
		now = time.Now
	}
	wait := cfg.Wait
	if wait == nil {
		wait = waitForContext
	}
	randReader := cfg.Rand
	if randReader == nil {
		randReader = rand.Reader
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	store := cfg.CredentialStore
	if store == nil {
		store = NewMemoryCredentialStore()
	}

	m := &Manager{
		cfg:             cfg,
		client:          cfg.Client,
		store:           store,
		health:          cfg.HealthSource,
		logger:          logger,
		now:             now,
		wait:            wait,
		rand:            randReader,
		status:          hoststatus.UnconfiguredRegistrationStatus(),
		enrollmentToken: cfg.EnrollmentToken,
	}
	// Keep the one-time token in exactly one place so it can be cleared after
	// a successful enrollment.
	m.cfg.EnrollmentToken = ""
	if cfg.ServerID != "" && cfg.HostToken != "" {
		m.creds = Credentials{ServerID: cfg.ServerID, HostToken: cfg.HostToken}
		m.hasCreds = true
	}
	return m, nil
}

// Status returns a copy of the current registration status. It always matches
// what was last published to the configured StatusStore.
func (m *Manager) Status() hoststatus.RegistrationStatus {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.status
}

// ServerID returns the current control-plane server id, or "" when no
// credentials have been resolved yet. It never exposes the host token.
func (m *Manager) ServerID() string {
	m.mu.RLock()
	defer m.mu.RUnlock()
	if !m.hasCreds {
		return ""
	}
	return m.creds.ServerID
}

// Run resolves credentials and runs enrollment (if needed) and the heartbeat
// loop until ctx is cancelled or an unrecoverable failure occurs.
//
// Return value contract:
//   - nil when ctx is cancelled (including cancellation before Run starts or
//     while waiting between requests) or when the manager is unconfigured;
//   - a non-nil, sanitized error when it stops because of an unrecoverable
//     failure: credential store load error, bounded enrollment failure (for
//     example 401/expired/409 or retryable errors after MaxEnrollAttempts), or
//     a heartbeat rejected with a non-retryable status such as 401 expired.
//     Enrollment and heartbeat failures wrap the underlying *APIError or
//     sentinel error so errors.As/errors.Is keep working;
//   - ErrAlreadyRunning when another Run call is still active.
//
// Status transitions:
//
//	no credentials and no enrollment token : stays unconfigured, no network I/O
//	enrollment                             : registering -> registered | failed
//	existing credentials                   : registering (verifying) -> registered | failed
//	heartbeat failure (retryable)          : failed -> ... -> registered after recovery
//	heartbeat credential rejection         : failed, Run returns an error
func (m *Manager) Run(ctx context.Context) error {
	if ctx.Err() != nil {
		return nil
	}
	if !m.beginRun() {
		return ErrAlreadyRunning
	}
	defer m.endRun()

	creds, hasCreds, err := m.resolveCredentials(ctx)
	if err != nil {
		if ctx.Err() != nil {
			return nil
		}
		reason := m.sanitizeReason("host registration could not start: " + m.errorText(err))
		m.setStatus(hoststatus.RegistrationStatus{State: hoststatus.RegistrationStateFailed, Reason: reason})
		m.logger.Error("host registration could not start", "error", m.scrub(err.Error()))
		return fmt.Errorf("controlplane: %s", reason)
	}
	if !hasCreds {
		if m.enrollmentTokenValue() == "" {
			m.setStatus(hoststatus.UnconfiguredRegistrationStatus())
			<-ctx.Done()
			return nil
		}
		result, err := m.enroll(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			reason := m.sanitizeReason("host enrollment failed: " + m.errorText(err))
			m.setStatus(hoststatus.RegistrationStatus{State: hoststatus.RegistrationStateFailed, Reason: reason})
			m.logger.Error("host enrollment failed", "error", m.scrub(err.Error()))
			return fmt.Errorf("controlplane: host enrollment failed: %w", err)
		}
		creds = Credentials{
			ServerID:           result.ServerID,
			HostToken:          result.HostToken,
			HostTokenExpiresAt: result.HostTokenExpiresAt,
		}
		m.setCredentials(creds)
		m.clearEnrollmentToken()
		// Persist even if the caller starts shutting down right now: the
		// enrollment token has been consumed and this host token is the only
		// way to keep the registration.
		saveCtx, cancelSave := context.WithTimeout(context.WithoutCancel(ctx), credentialSaveTimeout)
		saveErr := m.store.Save(saveCtx, creds)
		cancelSave()
		if saveErr != nil {
			// Registration succeeded on the control plane; keep heartbeating with
			// the in-memory credentials and surface the persistence problem as a
			// warning instead of a registration failure.
			m.logger.Warn("failed to persist host credentials; continuing with in-memory credentials",
				"serverId", creds.ServerID, "error", m.scrub(saveErr.Error()))
		}
		m.setStatus(hoststatus.RegistrationStatus{
			State:      hoststatus.RegistrationStateRegistered,
			Registered: true,
			ServerID:   creds.ServerID,
		})
		m.logger.Info("host enrolled with the control plane", "serverId", creds.ServerID)
	} else {
		m.setCredentials(creds)
		m.setStatus(hoststatus.RegistrationStatus{
			State:  hoststatus.RegistrationStateRegistering,
			Reason: reasonVerifyingCreds,
		})
	}
	return m.heartbeatLoop(ctx)
}

// resolveCredentials applies the documented precedence: explicit config
// credentials, then stored credentials, then nothing (caller falls back to
// enrollment). Incomplete stored credentials are reported as an error rather
// than silently overwritten.
func (m *Manager) resolveCredentials(ctx context.Context) (Credentials, bool, error) {
	if m.cfg.ServerID != "" && m.cfg.HostToken != "" {
		return Credentials{ServerID: m.cfg.ServerID, HostToken: m.cfg.HostToken}, true, nil
	}
	creds, ok, err := m.store.Load(ctx)
	if err != nil {
		return Credentials{}, false, fmt.Errorf("load host credentials: %w", err)
	}
	if !ok {
		return Credentials{}, false, nil
	}
	creds.ServerID = strings.TrimSpace(creds.ServerID)
	creds.HostToken = strings.TrimSpace(creds.HostToken)
	if !creds.Complete() {
		return Credentials{}, false, errors.New("stored host credentials are incomplete")
	}
	return creds, true, nil
}

// enroll reports "registering" and attempts enrollment up to
// MaxEnrollAttempts times. Only transient failures are retried; permanent
// failures (including 401/expired/409) stop immediately.
func (m *Manager) enroll(ctx context.Context) (*EnrollResult, error) {
	if m.cfg.LiveKitURL == "" {
		return nil, fmt.Errorf("%w: livekitUrl is required for host enrollment", ErrInvalidArgument)
	}
	m.setStatus(hoststatus.RegistrationStatus{
		State:  hoststatus.RegistrationStateRegistering,
		Reason: reasonRegisteringEnroll,
	})
	attempts := m.cfg.MaxEnrollAttempts
	var lastErr error
	for attempt := 1; attempt <= attempts; attempt++ {
		result, err := m.client.Enroll(ctx, m.enrollmentTokenValue(), m.cfg.LiveKitURL, m.cfg.PublicHost)
		if err == nil {
			return result, nil
		}
		lastErr = err
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if isPermanentError(err) {
			return nil, err
		}
		if attempt == attempts {
			break
		}
		delay := m.backoffDelay(attempt, err)
		m.logger.Warn("host enrollment attempt failed; retrying",
			"attempt", attempt,
			"maxAttempts", attempts,
			"retryInMs", delay.Milliseconds(),
			"error", m.scrub(err.Error()),
		)
		if waitErr := m.wait(ctx, delay); waitErr != nil {
			return nil, waitErr
		}
	}
	return nil, lastErr
}

// heartbeatLoop sends heartbeats sequentially until ctx is cancelled or the
// control plane rejects the host credential. It never sends overlapping
// heartbeats because a single goroutine performs request, status update and
// wait in order.
func (m *Manager) heartbeatLoop(ctx context.Context) error {
	interval := m.cfg.HeartbeatInterval
	failures := 0
	for {
		if ctx.Err() != nil {
			return nil
		}
		creds, ok := m.currentCredentials()
		if !ok || !creds.Complete() {
			return errors.New("controlplane: host credentials are missing")
		}

		request := m.buildHeartbeat(ctx)
		result, err := m.client.Heartbeat(ctx, creds.ServerID, creds.HostToken, request)
		waitFor := interval
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			if isPermanentError(err) {
				reason := m.sanitizeReason("host credentials rejected by the control plane: " + m.errorText(err))
				m.setStatus(hoststatus.RegistrationStatus{State: hoststatus.RegistrationStateFailed, Reason: reason})
				m.logger.Error("host credentials were rejected by the control plane; stopping heartbeat loop",
					"serverId", creds.ServerID,
					"error", m.scrub(err.Error()),
				)
				return fmt.Errorf("controlplane: host credentials rejected: %w", err)
			}
			failures++
			reason := m.sanitizeReason("host heartbeat failed: " + m.errorText(err))
			// Never report registered while heartbeats are failing.
			m.setStatus(hoststatus.RegistrationStatus{State: hoststatus.RegistrationStateFailed, Reason: reason})
			waitFor = m.backoffDelay(failures, err)
			m.logger.Warn("host heartbeat failed; retrying",
				"serverId", creds.ServerID,
				"failures", failures,
				"retryInMs", waitFor.Milliseconds(),
				"error", m.scrub(err.Error()),
			)
		} else {
			failures = 0
			if result.NextHeartbeatSeconds > 0 {
				interval = clampHeartbeatSeconds(result.NextHeartbeatSeconds)
			}
			waitFor = interval
			previous := m.Status()
			m.setStatus(hoststatus.RegistrationStatus{
				State:      hoststatus.RegistrationStateRegistered,
				Registered: true,
				ServerID:   creds.ServerID,
			})
			if previous.State != hoststatus.RegistrationStateRegistered {
				m.logger.Info("host registered with the control plane",
					"serverId", creds.ServerID,
					"nextHeartbeatSeconds", result.NextHeartbeatSeconds,
				)
			} else {
				m.logger.Debug("host heartbeat accepted",
					"serverId", creds.ServerID,
					"nextHeartbeatSeconds", result.NextHeartbeatSeconds,
				)
			}
		}
		if waitErr := m.wait(ctx, waitFor); waitErr != nil {
			if ctx.Err() != nil {
				return nil
			}
			return waitErr
		}
	}
}

// buildHeartbeat reads the HealthSource and builds the contract request. A nil
// source or unknown health yields livekitHealthy=false. Negative counters are
// dropped so the worker never rejects the heartbeat with a validation error.
func (m *Manager) buildHeartbeat(ctx context.Context) HeartbeatRequest {
	var snapshot HealthSnapshot
	if m.health != nil {
		snapshot = m.health.Health(ctx)
	}
	request := HeartbeatRequest{
		LivekitHealthy: snapshot.LivekitHealthy,
		ServerTime:     m.now().UTC(),
	}
	if snapshot.OnlineUsers != nil && *snapshot.OnlineUsers >= 0 {
		value := *snapshot.OnlineUsers
		request.OnlineUsers = &value
	}
	if snapshot.ActiveRooms != nil && *snapshot.ActiveRooms >= 0 {
		value := *snapshot.ActiveRooms
		request.ActiveRooms = &value
	}
	return request
}

// backoffDelay computes the wait before retry number failures+1 (failures is
// the number of consecutive failures so far). Retry-After is honored for API
// errors that carry it; otherwise the delay is exponential with equal jitter:
// minBackoff*2^(failures-1) capped at maxBackoff, then halved and extended by a
// random amount up to the other half, so the result stays within
// [delay/2, delay] and concurrent hosts do not retry in lockstep.
func (m *Manager) backoffDelay(failures int, err error) time.Duration {
	if failures < 1 {
		failures = 1
	}
	var apiErr *APIError
	if errors.As(err, &apiErr) && apiErr.RetryAfter > 0 {
		delay := apiErr.RetryAfter
		if delay < defaultMinBackoff {
			delay = defaultMinBackoff
		}
		if delay > defaultMaxBackoff {
			delay = defaultMaxBackoff
		}
		return delay
	}
	base := defaultMinBackoff
	for i := 1; i < failures; i++ {
		base *= 2
		if base >= defaultMaxBackoff {
			base = defaultMaxBackoff
			break
		}
	}
	if base > defaultMaxBackoff {
		base = defaultMaxBackoff
	}
	half := base / 2
	if half <= 0 {
		return base
	}
	jitter := half
	if value, ok := randomUint64(m.rand); ok {
		jitter = time.Duration(value % uint64(half))
	}
	delay := half + jitter
	if delay > defaultMaxBackoff {
		delay = defaultMaxBackoff
	}
	return delay
}

// setStatus normalizes and stores the status locally, then publishes it to the
// StatusStore. Only the Run goroutine mutates status, so publication order
// matches local order.
func (m *Manager) setStatus(status hoststatus.RegistrationStatus) {
	normalized := normalizeRegistrationStatus(status)
	m.mu.Lock()
	m.status = normalized
	m.mu.Unlock()
	if m.cfg.StatusStore != nil {
		m.cfg.StatusStore.Set(normalized)
	}
}

// normalizeRegistrationStatus mirrors hoststatus's consistency invariants:
// Registered implies state "registered"; any other state clears Registered and
// ServerID so a failed or unconfigured status can never look registered.
func normalizeRegistrationStatus(status hoststatus.RegistrationStatus) hoststatus.RegistrationStatus {
	if status.Registered {
		status.State = hoststatus.RegistrationStateRegistered
	}
	if status.State == "" {
		status.State = hoststatus.RegistrationStateUnconfigured
	}
	if status.State != hoststatus.RegistrationStateRegistered {
		status.Registered = false
		status.ServerID = ""
	}
	return status
}

func (m *Manager) setCredentials(creds Credentials) {
	m.mu.Lock()
	m.creds = creds
	m.hasCreds = creds.Complete()
	m.mu.Unlock()
}

func (m *Manager) currentCredentials() (Credentials, bool) {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.creds, m.hasCreds
}

func (m *Manager) enrollmentTokenValue() string {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.enrollmentToken
}

func (m *Manager) clearEnrollmentToken() {
	m.mu.Lock()
	m.enrollmentToken = ""
	m.mu.Unlock()
}

// secrets returns every bearer token currently known to the manager so
// scrubbing covers whichever one a message might echo.
func (m *Manager) secrets() []string {
	m.mu.RLock()
	defer m.mu.RUnlock()
	secrets := make([]string, 0, 3)
	if m.creds.HostToken != "" {
		secrets = append(secrets, m.creds.HostToken)
	}
	if m.cfg.HostToken != "" {
		secrets = append(secrets, m.cfg.HostToken)
	}
	if m.enrollmentToken != "" {
		secrets = append(secrets, m.enrollmentToken)
	}
	return secrets
}

// scrub removes secrets, control characters and excess length from log text.
func (m *Manager) scrub(text string) string {
	return sanitizeText(text, maxReasonLength, m.secrets()...)
}

// errorText renders err as scrubbed text without the redundant "controlplane:"
// package prefix, for embedding in a hoststatus reason.
func (m *Manager) errorText(err error) string {
	return strings.TrimPrefix(m.scrub(err.Error()), "controlplane: ")
}

// sanitizeReason builds a hoststatus-safe reason: single line, <= 512 bytes,
// with every known token removed.
func (m *Manager) sanitizeReason(text string) string {
	return sanitizeText(text, maxReasonLength, m.secrets()...)
}

func (m *Manager) beginRun() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.running {
		return false
	}
	m.running = true
	return true
}

func (m *Manager) endRun() {
	m.mu.Lock()
	m.running = false
	m.mu.Unlock()
}

// clampHeartbeatInterval bounds a configured cadence.
func clampHeartbeatInterval(d time.Duration) time.Duration {
	if d < MinHeartbeatInterval {
		return MinHeartbeatInterval
	}
	if d > MaxHeartbeatInterval {
		return MaxHeartbeatInterval
	}
	return d
}

// clampHeartbeatSeconds bounds a positive server-provided nextHeartbeatSeconds
// without overflowing time.Duration for absurd values.
func clampHeartbeatSeconds(seconds int) time.Duration {
	if seconds <= 0 {
		return 0
	}
	if seconds > int(MaxHeartbeatInterval/time.Second) {
		return MaxHeartbeatInterval
	}
	d := time.Duration(seconds) * time.Second
	if d < MinHeartbeatInterval {
		return MinHeartbeatInterval
	}
	return d
}

// waitForContext is the default ManagerConfig.Wait implementation.
func waitForContext(ctx context.Context, d time.Duration) error {
	if d <= 0 {
		select {
		case <-ctx.Done():
			return ctx.Err()
		default:
			return nil
		}
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

// randomUint64 reads eight bytes of jitter entropy from r.
func randomUint64(r io.Reader) (uint64, bool) {
	if r == nil {
		return 0, false
	}
	var buf [8]byte
	if _, err := io.ReadFull(r, buf[:]); err != nil {
		return 0, false
	}
	return binary.BigEndian.Uint64(buf[:]), true
}
