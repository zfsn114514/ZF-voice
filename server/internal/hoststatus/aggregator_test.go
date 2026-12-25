package hoststatus

import (
	"context"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestAggregatorDefaultsAndInvariants(t *testing.T) {
	started := time.Now().Add(-42 * time.Second)
	agg := NewAggregator(AggregatorConfig{
		Version:         "test-version",
		ServiceMode:     "windows-service",
		ProtocolVersion: 1,
		StartedAt:       started,
	})
	snap := agg.Snapshot(context.Background())
	if snap.SchemaVersion != SchemaVersion {
		t.Fatalf("SchemaVersion = %d, want %d", snap.SchemaVersion, SchemaVersion)
	}
	if snap.Timestamp == "" || snap.Management.UptimeSeconds < 40 {
		t.Fatalf("unexpected management snapshot: %+v", snap.Management)
	}
	if !snap.Management.OK || snap.Management.State != ManagementStateRunning ||
		snap.Management.Version != "test-version" || snap.Management.ServiceMode != "windows-service" ||
		snap.Management.ProtocolVersion != 1 {
		t.Fatalf("unexpected management status: %+v", snap.Management)
	}
	if snap.LiveKit.Managed || snap.LiveKit.Process.Running || snap.LiveKit.Process.State != ProcessStateStopped ||
		snap.LiveKit.Health.Ready || snap.LiveKit.Health.State != HealthStateUnknown {
		t.Fatalf("unexpected unmanaged LiveKit status: %+v", snap.LiveKit)
	}
	if snap.Registration.State != RegistrationStateUnconfigured || snap.Registration.Registered {
		t.Fatalf("unexpected default registration: %+v", snap.Registration)
	}
	if snap.PublicReachability.State != ReachabilityStateUnverified || snap.PublicReachability.Reachable {
		t.Fatalf("unexpected default public reachability: %+v", snap.PublicReachability)
	}
}

func TestAggregatorEnforcesConsistencyInvariants(t *testing.T) {
	agg := NewAggregator(AggregatorConfig{
		LiveKit: LiveKitStatusSourceFunc(func() LiveKitStatus {
			return LiveKitStatus{
				Managed: true,
				Process: LiveKitProcessStatus{State: ProcessStateRestarting, Running: false, PID: 9999},
				Health:  LiveKitHealthStatus{State: HealthStateHealthy, Ready: true},
			}
		}),
		Registration: RegistrationStoreFunc(func() RegistrationStatus {
			return RegistrationStatus{State: RegistrationStateUnconfigured, Registered: true, ServerID: "srv-1"}
		}),
		PublicReachability: PublicReachabilitySourceFunc(func(context.Context) PublicReachabilityStatus {
			return PublicReachabilityStatus{State: ReachabilityStateUnverified, Reachable: true, Target: "https://voice.example.com:8443/?secret=1"}
		}),
	})
	snap := agg.Snapshot(context.Background())
	if snap.LiveKit.Process.PID != 0 || snap.LiveKit.Health.Ready {
		t.Fatalf("stopped process must not report healthy readiness: %+v", snap.LiveKit)
	}
	if snap.Registration.State != RegistrationStateRegistered || !snap.Registration.Registered {
		t.Fatalf("registered=true must imply state=registered: %+v", snap.Registration)
	}
	if snap.PublicReachability.State != ReachabilityStateReachable || !snap.PublicReachability.Reachable {
		t.Fatalf("reachable=true must imply state=reachable: %+v", snap.PublicReachability)
	}
}

func TestMemoryRegistrationStoreConcurrent(t *testing.T) {
	store := NewMemoryRegistrationStore()
	var wg sync.WaitGroup
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			for j := 0; j < 100; j++ {
				if (i+j)%3 == 0 {
					store.Set(RegistrationStatus{
						State: RegistrationStateRegistered, Registered: true,
						ServerID: "server-1", Reason: "ok",
					})
				} else {
					store.Set(UnconfiguredRegistrationStatus())
				}
				got := store.RegistrationStatus()
				if got.Registered && got.State != RegistrationStateRegistered {
					t.Errorf("inconsistent registration store state: %+v", got)
				}
			}
		}(i)
	}
	wg.Wait()
	if got := store.RegistrationStatus(); got.State != RegistrationStateUnconfigured && got.State != RegistrationStateRegistered {
		t.Fatalf("unexpected final state: %+v", got)
	}
}

func TestCachedPublicReachabilityTTLAndSingleFlight(t *testing.T) {
	var calls atomic.Int32
	release := make(chan struct{})
	source := PublicReachabilitySourceFunc(func(context.Context) PublicReachabilityStatus {
		calls.Add(1)
		<-release
		return PublicReachabilityStatus{
			State: ReachabilityStateReachable, Reachable: true,
			Target: "https://voice.example.com:8443", Reason: "ok",
		}
	})
	cached := NewCachedPublicReachability(source, 60*time.Millisecond)

	const n = 12
	var wg sync.WaitGroup
	results := make([]PublicReachabilityStatus, n)
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			results[i] = cached.PublicReachabilityStatus(context.Background())
		}(i)
	}
	// Give the single-flight leader a moment to enter the source before releasing.
	deadline := time.Now().Add(2 * time.Second)
	for calls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	close(release)
	wg.Wait()
	if got := calls.Load(); got != 1 {
		t.Fatalf("concurrent refreshes made %d calls, want 1", got)
	}
	for i, r := range results {
		if !r.Reachable || r.State != ReachabilityStateReachable {
			t.Fatalf("result[%d] = %+v, want reachable", i, r)
		}
	}

	// Within TTL: no additional outbound call.
	if got := cached.PublicReachabilityStatus(context.Background()); !got.Reachable {
		t.Fatalf("cached result should be reachable: %+v", got)
	}
	if calls.Load() != 1 {
		t.Fatalf("cache hit should not refresh, calls = %d", calls.Load())
	}
	time.Sleep(70 * time.Millisecond)
	if got := cached.PublicReachabilityStatus(context.Background()); !got.Reachable {
		t.Fatalf("refreshed result should be reachable: %+v", got)
	}
	if calls.Load() != 2 {
		t.Fatalf("expired cache should refresh once, calls = %d", calls.Load())
	}
}
