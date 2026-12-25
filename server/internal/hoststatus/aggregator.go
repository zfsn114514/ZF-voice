package hoststatus

import (
	"context"
	"strings"
	"sync"
	"time"
)

// DefaultPublicReachabilityTTL bounds how long a public reachability result is
// cached before a UI poll may trigger a fresh outbound probe.
const DefaultPublicReachabilityTTL = 15 * time.Second

// RegistrationStore supplies the current control-plane registration state.
// Implementations must be safe for concurrent use.
type RegistrationStore interface {
	RegistrationStatus() RegistrationStatus
}

// RegistrationStoreFunc adapts a function to RegistrationStore.
type RegistrationStoreFunc func() RegistrationStatus

// RegistrationStatus implements RegistrationStore.
func (f RegistrationStoreFunc) RegistrationStatus() RegistrationStatus {
	return f()
}

// MemoryRegistrationStore is a concurrency-safe in-memory registration store.
// It starts in the honest "unconfigured" state and never claims registration
// unless a control-plane client explicitly publishes a registered state.
type MemoryRegistrationStore struct {
	mu     sync.RWMutex
	status RegistrationStatus
}

func NewMemoryRegistrationStore() *MemoryRegistrationStore {
	return &MemoryRegistrationStore{status: UnconfiguredRegistrationStatus()}
}

func (s *MemoryRegistrationStore) Set(status RegistrationStatus) {
	s.mu.Lock()
	defer s.mu.Unlock()
	normalizeRegistration(&status)
	s.status = status
}

func (s *MemoryRegistrationStore) RegistrationStatus() RegistrationStatus {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.status
}

// LiveKitStatusSourceFunc adapts a function to LiveKitStatusSource.
type LiveKitStatusSourceFunc func() LiveKitStatus

// LiveKitStatus implements LiveKitStatusSource.
func (f LiveKitStatusSourceFunc) LiveKitStatus() LiveKitStatus {
	return f()
}

// PublicReachabilitySource supplies the most recent public reachability state.
// Implementations must be safe for concurrent use and honor ctx cancellation.
type PublicReachabilitySource interface {
	PublicReachabilityStatus(ctx context.Context) PublicReachabilityStatus
}

// PublicReachabilitySourceFunc adapts a function to PublicReachabilitySource.
type PublicReachabilitySourceFunc func(ctx context.Context) PublicReachabilityStatus

// PublicReachabilityStatus implements PublicReachabilitySource.
func (f PublicReachabilitySourceFunc) PublicReachabilityStatus(ctx context.Context) PublicReachabilityStatus {
	return f(ctx)
}

// AggregatorConfig configures a five-dimension status snapshot provider.
type AggregatorConfig struct {
	Version            string
	ServiceMode        string
	ProtocolVersion    int
	StartedAt          time.Time
	LiveKit            LiveKitStatusSource
	Registration       RegistrationStore
	PublicReachability PublicReachabilitySource
}

// Aggregator combines independent status sources into one consistent snapshot.
// It never infers one dimension from another (for example, local LiveKit health
// never implies control-plane registration or public reachability).
type Aggregator struct {
	version            string
	serviceMode        string
	protocolVersion    int
	startedAt          time.Time
	liveKit            LiveKitStatusSource
	registration       RegistrationStore
	publicReachability PublicReachabilitySource
}

func NewAggregator(cfg AggregatorConfig) *Aggregator {
	startedAt := cfg.StartedAt
	if startedAt.IsZero() {
		startedAt = time.Now().UTC()
	}
	if cfg.ServiceMode == "" {
		cfg.ServiceMode = "console"
	}
	agg := &Aggregator{
		version:            cfg.Version,
		serviceMode:        cfg.ServiceMode,
		protocolVersion:    cfg.ProtocolVersion,
		startedAt:          startedAt,
		liveKit:            cfg.LiveKit,
		registration:       cfg.Registration,
		publicReachability: cfg.PublicReachability,
	}
	if agg.registration == nil {
		agg.registration = NewMemoryRegistrationStore()
	}
	return agg
}

// Snapshot returns a consistent point-in-time status snapshot.
func (a *Aggregator) Snapshot(ctx context.Context) StatusSnapshot {
	snap := StatusSnapshot{
		SchemaVersion: SchemaVersion,
		Timestamp:     time.Now().UTC().Format(time.RFC3339Nano),
		Management: ManagementStatus{
			OK:              true,
			State:           ManagementStateRunning,
			Version:         a.version,
			ServiceMode:     a.serviceMode,
			ProtocolVersion: a.protocolVersion,
			UptimeSeconds:   int64(time.Since(a.startedAt).Seconds()),
		},
		Registration:       UnconfiguredRegistrationStatus(),
		PublicReachability: UnverifiedPublicReachabilityStatus("no public endpoint is configured; public reachability has not been verified"),
	}

	if a.liveKit != nil {
		snap.LiveKit = a.liveKit.LiveKitStatus()
	} else {
		snap.LiveKit = UnmanagedLiveKitStatus("")
	}
	normalizeLiveKit(&snap.LiveKit)

	snap.Registration = a.registration.RegistrationStatus()
	normalizeRegistration(&snap.Registration)

	if a.publicReachability != nil {
		snap.PublicReachability = a.publicReachability.PublicReachabilityStatus(ctx)
	}
	normalizePublicReachability(&snap.PublicReachability)
	return snap
}

// NormalizeSnapshot enforces the five-dimension consistency invariants on any
// snapshot before it is returned to an authorized management client.
func NormalizeSnapshot(snap *StatusSnapshot) {
	if snap.SchemaVersion == 0 {
		snap.SchemaVersion = SchemaVersion
	}
	if snap.Timestamp == "" {
		snap.Timestamp = time.Now().UTC().Format(time.RFC3339Nano)
	}
	// A response over the authenticated IPC proves the management API is alive.
	snap.Management.OK = true
	if snap.Management.State == "" {
		snap.Management.State = ManagementStateRunning
	}
	normalizeLiveKit(&snap.LiveKit)
	normalizeRegistration(&snap.Registration)
	normalizePublicReachability(&snap.PublicReachability)
}

func normalizeLiveKit(lk *LiveKitStatus) {
	if !lk.Managed {
		lk.Process.State = ProcessStateStopped
		lk.Process.Running = false
		lk.Process.PID = 0
		lk.Health.State = HealthStateUnknown
		lk.Health.Ready = false
		lk.Health.ConsecutiveFailures = 0
		return
	}
	if !lk.Process.Running {
		lk.Process.PID = 0
		lk.Health.Ready = false
	}
}

func normalizeRegistration(reg *RegistrationStatus) {
	if reg.Registered {
		reg.State = RegistrationStateRegistered
	}
	if reg.State == "" {
		reg.State = RegistrationStateUnconfigured
	}
	if reg.State != RegistrationStateRegistered {
		reg.Registered = false
		reg.ServerID = ""
	}
}

func normalizePublicReachability(pr *PublicReachabilityStatus) {
	if pr.Reachable {
		pr.State = ReachabilityStateReachable
	}
	if pr.State == "" {
		pr.State = ReachabilityStateUnverified
	}
	if pr.State != ReachabilityStateReachable {
		pr.Reachable = false
	}
}

type reachabilityFlight struct {
	done   chan struct{}
	result PublicReachabilityStatus
}

// CachedPublicReachability caches reachability results for a bounded TTL and
// coalesces concurrent refreshes with single-flight semantics so UI polling
// cannot amplify outbound probes.
type CachedPublicReachability struct {
	source PublicReachabilitySource
	ttl    time.Duration

	mu        sync.Mutex
	cached    PublicReachabilityStatus
	expiresAt time.Time
	flight    *reachabilityFlight
}

func NewCachedPublicReachability(source PublicReachabilitySource, ttl time.Duration) *CachedPublicReachability {
	if ttl <= 0 {
		ttl = DefaultPublicReachabilityTTL
	}
	return &CachedPublicReachability{source: source, ttl: ttl}
}

func (c *CachedPublicReachability) PublicReachabilityStatus(ctx context.Context) PublicReachabilityStatus {
	if c.source == nil {
		return UnverifiedPublicReachabilityStatus("no public endpoint check is configured")
	}
	c.mu.Lock()
	if !c.expiresAt.IsZero() && time.Now().Before(c.expiresAt) {
		result := c.cached
		c.mu.Unlock()
		return result
	}
	if c.flight != nil {
		flight := c.flight
		c.mu.Unlock()
		select {
		case <-flight.done:
			return flight.result
		case <-ctx.Done():
			return UnverifiedPublicReachabilityStatus("public reachability check was cancelled")
		}
	}
	flight := &reachabilityFlight{done: make(chan struct{})}
	c.flight = flight
	c.mu.Unlock()

	result := c.source.PublicReachabilityStatus(ctx)
	normalizePublicReachability(&result)

	c.mu.Lock()
	c.cached = result
	c.expiresAt = time.Now().Add(c.ttl)
	c.flight = nil
	flight.result = result
	close(flight.done)
	c.mu.Unlock()
	return result
}

// sanitizeReason removes control characters and bounds diagnostic reason strings
// so they cannot leak multi-line configuration or blow up IPC frame sizes.
func sanitizeReason(s string) string {
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > 512 {
		s = strings.TrimSpace(s[:512])
	}
	return s
}
