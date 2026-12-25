package ratelimit

import (
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

type testClock struct {
	mu sync.Mutex
	t  time.Time
}

func newTestClock() *testClock {
	return &testClock{t: time.Date(2026, 12, 25, 10, 0, 0, 0, time.UTC)}
}

func (c *testClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *testClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

func (c *testClock) Set(t time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = t
}

func newTestLimiter(t *testing.T, limit, maxBuckets int, window time.Duration, clock *testClock) *Limiter {
	t.Helper()
	l, err := New(Config{Limit: limit, Window: window, MaxBuckets: maxBuckets, Now: clock.Now})
	if err != nil {
		t.Fatalf("New() error = %v", err)
	}
	if l == nil {
		t.Fatal("New() returned nil limiter for positive limit")
	}
	return l
}

func TestNewValidationAndDisabled(t *testing.T) {
	if _, err := New(Config{Limit: -1, Window: time.Minute}); err == nil {
		t.Fatal("New() accepted a negative limit")
	}
	if _, err := New(Config{Limit: 1, Window: 0}); err == nil {
		t.Fatal("New() accepted a zero window")
	}
	if _, err := New(Config{Limit: 1, Window: -time.Second}); err == nil {
		t.Fatal("New() accepted a negative window")
	}

	disabled, err := New(Config{Limit: 0})
	if err != nil {
		t.Fatalf("New(Limit: 0) error = %v", err)
	}
	if disabled != nil {
		t.Fatal("New(Limit: 0) returned a non-nil limiter")
	}
	if got := disabled.Size(); got != 0 {
		t.Fatalf("nil limiter Size() = %d, want 0", got)
	}
	if got := disabled.Limit(); got != 0 {
		t.Fatalf("nil limiter Limit() = %d, want 0", got)
	}
	if d := disabled.Check("k"); !d.Allowed || d.Limit != 0 || d.Remaining != 0 || d.RetryAfterSeconds != 0 {
		t.Fatalf("nil limiter decision = %+v", d)
	}
}

func TestDefaultsWindowAndMaxBuckets(t *testing.T) {
	clock := newTestClock()
	l := newTestLimiter(t, 5, 0, time.Minute, clock)
	if l.maxBuckets != DefaultMaxBuckets {
		t.Fatalf("maxBuckets = %d, want %d", l.maxBuckets, DefaultMaxBuckets)
	}
	// A nil Now defaults to time.Now and must not panic.
	defaultNow, err := New(Config{Limit: 1, Window: time.Minute})
	if err != nil || defaultNow == nil {
		t.Fatalf("New() with nil Now = (%v, %v)", defaultNow, err)
	}
	if d := defaultNow.Check("k"); !d.Allowed || d.Limit != 1 {
		t.Fatalf("default-clock decision = %+v", d)
	}
}

func TestFixedWindowAllowRemainingResetAndRetryAfter(t *testing.T) {
	clock := newTestClock()
	// 10:00:30.400 => window [10:00:00, 10:01:00), reset at 10:01:00.
	clock.Set(time.Date(2026, 12, 25, 10, 0, 30, 400_000_000, time.UTC))
	l := newTestLimiter(t, 3, 0, time.Minute, clock)

	resetUnix := time.Date(2026, 12, 25, 10, 1, 0, 0, time.UTC).Unix()
	for i, wantRemaining := range []int{2, 1, 0} {
		d := l.Check("user:u1")
		if !d.Allowed || d.Limit != 3 || d.Remaining != wantRemaining || d.ResetUnix != resetUnix || d.RetryAfterSeconds != 0 {
			t.Fatalf("check %d = %+v, want allowed limit=3 remaining=%d reset=%d retry=0", i+1, d, wantRemaining, resetUnix)
		}
	}

	// 4th request in the same window is rejected; 29.6s remain => ceil => 30.
	rejected := l.Check("user:u1")
	if rejected.Allowed || rejected.Limit != 3 || rejected.Remaining != 0 || rejected.ResetUnix != resetUnix || rejected.RetryAfterSeconds != 30 {
		t.Fatalf("rejected decision = %+v, want allowed=false remaining=0 retry=30", rejected)
	}

	// Even at 59.999s the wait rounds up to 1 second, never 0.
	clock.Set(time.Date(2026, 12, 25, 10, 0, 59, 999_000_000, time.UTC))
	rejected = l.Check("user:u1")
	if rejected.Allowed || rejected.RetryAfterSeconds != 1 {
		t.Fatalf("boundary rejected decision = %+v, want allowed=false retry=1", rejected)
	}

	// Exactly at the window boundary the bucket resets and admits again.
	clock.Set(time.Date(2026, 12, 25, 10, 1, 0, 0, time.UTC))
	next := l.Check("user:u1")
	nextReset := time.Date(2026, 12, 25, 10, 2, 0, 0, time.UTC).Unix()
	if !next.Allowed || next.Remaining != 2 || next.ResetUnix != nextReset || next.RetryAfterSeconds != 0 {
		t.Fatalf("next-window decision = %+v, want allowed remaining=2 reset=%d", next, nextReset)
	}
	if got := l.Size(); got != 1 {
		t.Fatalf("Size() = %d, want 1 after window rollover", got)
	}
}

func TestResetUnixUsesFloorAndWindowAlignment(t *testing.T) {
	clock := newTestClock()
	// 10:00:00.000 is aligned; reset is 10:01:00.000 exactly.
	l := newTestLimiter(t, 1, 0, time.Minute, clock)
	d := l.Check("k")
	wantReset := time.Date(2026, 12, 25, 10, 1, 0, 0, time.UTC).Unix()
	if d.ResetUnix != wantReset {
		t.Fatalf("ResetUnix = %d, want %d", d.ResetUnix, wantReset)
	}
	// A 90 second window starting at 10:00:00 resets at 10:01:30.
	clock.Set(time.Date(2026, 12, 25, 10, 0, 10, 0, time.UTC))
	l90 := newTestLimiter(t, 1, 0, 90*time.Second, clock)
	d = l90.Check("k")
	wantReset = time.Date(2026, 12, 25, 10, 1, 30, 0, time.UTC).Unix()
	if d.ResetUnix != wantReset {
		t.Fatalf("90s window ResetUnix = %d, want %d", d.ResetUnix, wantReset)
	}
}

func TestCheckMultipleKeysIsAtomicAndReportsTightestBucket(t *testing.T) {
	clock := newTestClock()
	l := newTestLimiter(t, 2, 0, time.Minute, clock)

	// First request touches all three dimensions.
	d := l.Check("server:s", "channel:c", "user:u")
	if !d.Allowed || d.Remaining != 1 {
		t.Fatalf("first multi-key check = %+v", d)
	}
	// Second consumes the remaining allowance on every key.
	d = l.Check("server:s", "channel:c", "user:u")
	if !d.Allowed || d.Remaining != 0 {
		t.Fatalf("second multi-key check = %+v", d)
	}
	// Third is rejected; every key is counted so the decision is stable.
	d = l.Check("server:s", "channel:c", "user:u")
	if d.Allowed || d.Remaining != 0 || d.RetryAfterSeconds != 60 {
		t.Fatalf("third multi-key check = %+v, want rejected retry=60", d)
	}

	// A different channel and user on the same server is still blocked by the
	// server dimension, while a different server is unaffected.
	if d := l.Check("server:s", "channel:other", "user:other"); d.Allowed {
		t.Fatalf("different user/channel on exhausted server was allowed: %+v", d)
	}
	if d := l.Check("server:s2", "channel:c2", "user:u2"); !d.Allowed || d.Remaining != 1 {
		t.Fatalf("different server should be independent: %+v", d)
	}

	// An unrelated key starts with a full allowance.
	if d := l.Check("fresh:x"); !d.Allowed || d.Remaining != 1 {
		t.Fatalf("fresh key = %+v", d)
	}
	l2 := newTestLimiter(t, 3, 0, time.Minute, clock)
	if d := l2.Check("a"); !d.Allowed || d.Remaining != 2 {
		t.Fatalf("l2 a #1 = %+v", d)
	}
	if d := l2.Check("a"); !d.Allowed || d.Remaining != 1 {
		t.Fatalf("l2 a #2 = %+v", d)
	}
	// a was used twice (remaining 1) and b not at all; this request brings a
	// to its limit (remaining 0) and b to remaining 2, so the tightest bucket
	// is a with 0 remaining.
	if d := l2.Check("a", "b"); !d.Allowed || d.Remaining != 0 {
		t.Fatalf("l2 (a,b) = %+v, want allowed remaining=0 (tightest is a)", d)
	}
	// a now at limit 3; b used once. Checking (b, c) stays allowed and the
	// tightest bucket is b with 1 remaining.
	if d := l2.Check("b", "c"); !d.Allowed || d.Remaining != 1 {
		t.Fatalf("l2 (b,c) = %+v, want allowed remaining=1", d)
	}
	if d := l2.Check("a"); d.Allowed {
		t.Fatalf("a should be exhausted: %+v", d)
	}
}

func TestKeysAreIndependentAcrossWindows(t *testing.T) {
	clock := newTestClock()
	l := newTestLimiter(t, 1, 0, time.Minute, clock)
	if d := l.Check("a"); !d.Allowed {
		t.Fatalf("a first = %+v", d)
	}
	if d := l.Check("a"); d.Allowed {
		t.Fatalf("a second = %+v", d)
	}
	if d := l.Check("b"); !d.Allowed || d.Remaining != 0 {
		t.Fatalf("b first = %+v, want allowed remaining=0", d)
	}
	clock.Advance(time.Minute)
	if d := l.Check("a"); !d.Allowed || d.Remaining != 0 {
		t.Fatalf("a after reset = %+v", d)
	}
	if got := l.Size(); got != 2 {
		t.Fatalf("Size() = %d, want 2", got)
	}
}

func TestZeroKeysDoNotConsumeBuckets(t *testing.T) {
	clock := newTestClock()
	l := newTestLimiter(t, 1, 0, time.Minute, clock)
	for i := 0; i < 3; i++ {
		d := l.Check()
		if !d.Allowed || d.Limit != 1 || d.Remaining != 1 || d.RetryAfterSeconds != 0 {
			t.Fatalf("empty-key check %d = %+v", i, d)
		}
		wantReset := time.Date(2026, 12, 25, 10, 1, 0, 0, time.UTC).Unix()
		if d.ResetUnix != wantReset {
			t.Fatalf("empty-key ResetUnix = %d, want %d", d.ResetUnix, wantReset)
		}
	}
	if got := l.Size(); got != 0 {
		t.Fatalf("Size() = %d, want 0", got)
	}
}

func TestMaxBucketsEvictsOldestInsertion(t *testing.T) {
	clock := newTestClock()
	l := newTestLimiter(t, 1, 3, time.Minute, clock)

	if d := l.Check("a"); !d.Allowed {
		t.Fatalf("a = %+v", d)
	}
	if d := l.Check("b"); !d.Allowed {
		t.Fatalf("b = %+v", d)
	}
	if d := l.Check("c"); !d.Allowed {
		t.Fatalf("c = %+v", d)
	}
	if got := l.Size(); got != 3 {
		t.Fatalf("Size() = %d, want 3", got)
	}
	// Inserting a fourth key evicts the oldest insertion ("a").
	if d := l.Check("d"); !d.Allowed {
		t.Fatalf("d = %+v", d)
	}
	if got := l.Size(); got != 3 {
		t.Fatalf("Size() after insert = %d, want 3", got)
	}
	// "a" was evicted, so it starts a fresh bucket and is admitted again.
	if d := l.Check("a"); !d.Allowed {
		t.Fatalf("evicted a should start fresh: %+v", d)
	}
	if got := l.Size(); got != 3 {
		t.Fatalf("Size() after reinsert = %d, want 3", got)
	}
	// "b" is now the oldest tracked bucket and was evicted by the reinsert of
	// "a"; it should also start fresh.
	if d := l.Check("b"); !d.Allowed {
		t.Fatalf("b should have been evicted and start fresh: %+v", d)
	}
}

func TestEvictionWithSmallCapAndRepeatedKeys(t *testing.T) {
	clock := newTestClock()
	l := newTestLimiter(t, 5, 2, time.Minute, clock)
	for i := 0; i < 5; i++ {
		if d := l.Check("a"); !d.Allowed {
			t.Fatalf("a #%d = %+v", i+1, d)
		}
	}
	if d := l.Check("b"); !d.Allowed {
		t.Fatalf("b = %+v", d)
	}
	if got := l.Size(); got != 2 {
		t.Fatalf("Size() = %d, want 2", got)
	}
	if d := l.Check("c"); !d.Allowed {
		t.Fatalf("c = %+v", d)
	}
	if got := l.Size(); got != 2 {
		t.Fatalf("Size() after c = %d, want 2", got)
	}
	// "a" is the oldest insertion and was evicted, so it is admitted fresh
	// with a full allowance instead of being rejected.
	if d := l.Check("a"); !d.Allowed || d.Remaining != 4 {
		t.Fatalf("a after eviction = %+v, want allowed remaining=4", d)
	}
}

func TestClockRollbackResetsStaleWindow(t *testing.T) {
	clock := newTestClock()
	l := newTestLimiter(t, 1, 0, time.Minute, clock)
	if d := l.Check("k"); !d.Allowed {
		t.Fatalf("first check = %+v", d)
	}
	clock.Advance(time.Minute)
	if d := l.Check("k"); !d.Allowed {
		t.Fatalf("second window check = %+v", d)
	}
	// Move the clock back into the previous window. The stored bucket belongs
	// to a different window, so it must reset instead of inheriting the old
	// count, and the reported reset must still be in the future.
	clock.Set(time.Date(2026, 12, 25, 10, 0, 30, 0, time.UTC))
	d := l.Check("k")
	if !d.Allowed || d.RetryAfterSeconds != 0 {
		t.Fatalf("rollback check = %+v, want allowed", d)
	}
	wantReset := time.Date(2026, 12, 25, 10, 1, 0, 0, time.UTC).Unix()
	if d.ResetUnix != wantReset {
		t.Fatalf("rollback ResetUnix = %d, want %d", d.ResetUnix, wantReset)
	}
	if got := l.limit; got != 1 {
		t.Fatalf("limit mutated")
	}
}

func TestConcurrentChecksNeverOverAdmit(t *testing.T) {
	clock := newTestClock()
	const (
		limit    = 100
		requests = 500
	)
	l := newTestLimiter(t, limit, 0, time.Minute, clock)
	var allowed atomic.Int64
	var rejected atomic.Int64
	var wg sync.WaitGroup
	for i := 0; i < requests; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			d := l.Check("server:s", "channel:c", "user:u")
			if d.Allowed {
				allowed.Add(1)
			} else {
				rejected.Add(1)
				if d.RetryAfterSeconds < 1 || d.Remaining != 0 {
					t.Errorf("rejected decision invalid: %+v", d)
				}
			}
			if d.Remaining < 0 || d.Remaining > limit {
				t.Errorf("remaining out of range: %+v", d)
			}
		}()
	}
	wg.Wait()
	if got := allowed.Load(); got != limit {
		t.Fatalf("allowed = %d, want %d", got, limit)
	}
	if got := rejected.Load(); got != requests-limit {
		t.Fatalf("rejected = %d, want %d", got, requests-limit)
	}
	if got := l.Size(); got != 3 {
		t.Fatalf("Size() = %d, want 3", got)
	}
}

func TestConcurrentIndependentKeysAndEviction(t *testing.T) {
	clock := newTestClock()
	l := newTestLimiter(t, 2, 8, time.Minute, clock)
	var wg sync.WaitGroup
	for i := 0; i < 32; i++ {
		key := string(rune('a' + i%16))
		wg.Add(1)
		go func(k string) {
			defer wg.Done()
			for j := 0; j < 10; j++ {
				l.Check(k)
			}
		}(key)
	}
	wg.Wait()
	if got := l.Size(); got > 8 {
		t.Fatalf("Size() = %d exceeds MaxBuckets 8", got)
	}
}
