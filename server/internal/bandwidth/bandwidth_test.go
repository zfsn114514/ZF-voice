package bandwidth

import (
	"bytes"
	"context"
	"errors"
	"io"
	"sync"
	"testing"
	"time"
)

type fakeClock struct {
	mu     sync.Mutex
	now    time.Time
	sleeps []time.Duration
}

func newFakeClock() *fakeClock {
	return &fakeClock{now: time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)}
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *fakeClock) Sleep(ctx context.Context, d time.Duration) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	c.mu.Lock()
	c.now = c.now.Add(d)
	c.sleeps = append(c.sleeps, d)
	c.mu.Unlock()
	return nil
}

func (c *fakeClock) advance(d time.Duration) {
	c.mu.Lock()
	c.now = c.now.Add(d)
	c.mu.Unlock()
}

func (c *fakeClock) set(t time.Time) {
	c.mu.Lock()
	c.now = t
	c.mu.Unlock()
}

func (c *fakeClock) snapshot() []time.Duration {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make([]time.Duration, len(c.sleeps))
	copy(out, c.sleeps)
	return out
}

func (c *fakeClock) totalSlept() time.Duration {
	var total time.Duration
	for _, d := range c.snapshot() {
		total += d
	}
	return total
}

func newFakeLimiter(t *testing.T, bytesPerSecond int64) (*Limiter, *fakeClock) {
	t.Helper()
	clock := newFakeClock()
	l, err := NewLimiter(Config{BytesPerSecond: bytesPerSecond, Now: clock.Now, Sleep: clock.Sleep})
	if err != nil {
		t.Fatalf("NewLimiter(%d): %v", bytesPerSecond, err)
	}
	if l == nil {
		t.Fatalf("NewLimiter(%d) returned nil limiter", bytesPerSecond)
	}
	return l, clock
}

func TestNewLimiterZeroDisablesAndNegativeRejected(t *testing.T) {
	l, err := NewLimiter(Config{BytesPerSecond: 0})
	if err != nil || l != nil {
		t.Fatalf("NewLimiter(0) = (%v, %v), want (nil, nil)", l, err)
	}
	if _, err := NewLimiter(Config{BytesPerSecond: -1}); err == nil {
		t.Fatal("NewLimiter(-1) succeeded, want error")
	}
}

func TestNewLimiterDefaultsWorkWithoutSleeping(t *testing.T) {
	// A huge rate makes the initial burst cover the request, proving the
	// default clock/sleep path is wired without actually waiting.
	l, err := NewLimiter(Config{BytesPerSecond: 1 << 30})
	if err != nil || l == nil {
		t.Fatalf("NewLimiter defaults = (%v, %v)", l, err)
	}
	if got := l.Rate(); got != 1<<30 {
		t.Fatalf("Rate() = %d, want %d", got, 1<<30)
	}
	if err := l.Wait(context.Background(), 1024); err != nil {
		t.Fatalf("Wait small request: %v", err)
	}
	// After the burst is exhausted a cancelled context must abort the wait.
	l2, err := NewLimiter(Config{BytesPerSecond: 1})
	if err != nil || l2 == nil {
		t.Fatalf("NewLimiter(1) = (%v, %v)", l2, err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := l2.Wait(ctx, 2); !errors.Is(err, context.Canceled) {
		t.Fatalf("Wait with cancelled context = %v, want context.Canceled", err)
	}
}

func TestNilLimiterIsUnlimited(t *testing.T) {
	var l *Limiter
	if got := l.Rate(); got != 0 {
		t.Fatalf("nil Rate() = %d, want 0", got)
	}
	if err := l.Wait(context.Background(), 1<<20); err != nil {
		t.Fatalf("nil Wait = %v", err)
	}
	src := bytes.NewReader([]byte("hello"))
	if got := NewReader(context.Background(), src, nil); got != src {
		t.Fatal("NewReader with nil limiter did not return the original reader")
	}
	if got := NewReader(context.Background(), nil, mustLimiter(t, 10)); got != nil {
		t.Fatal("NewReader with nil reader did not return nil")
	}
}

func mustLimiter(t *testing.T, rate int64) *Limiter {
	t.Helper()
	l, err := NewLimiter(Config{BytesPerSecond: rate})
	if err != nil || l == nil {
		t.Fatalf("NewLimiter(%d) = (%v, %v)", rate, l, err)
	}
	return l
}

func TestWaitAllowsInitialBurstThenPaces(t *testing.T) {
	l, clock := newFakeLimiter(t, 1000)
	ctx := context.Background()

	// The bucket starts full: one second of traffic (1000 bytes) is free.
	if err := l.Wait(ctx, 1000); err != nil {
		t.Fatalf("Wait burst: %v", err)
	}
	if got := len(clock.snapshot()); got != 0 {
		t.Fatalf("burst caused %d sleeps, want 0", got)
	}
	if err := l.Wait(ctx, 250); err != nil {
		t.Fatalf("Wait 250: %v", err)
	}
	if err := l.Wait(ctx, 750); err != nil {
		t.Fatalf("Wait 750: %v", err)
	}
	sleeps := clock.snapshot()
	if len(sleeps) != 2 || sleeps[0] != 250*time.Millisecond || sleeps[1] != 750*time.Millisecond {
		t.Fatalf("sleeps = %v, want [250ms 750ms]", sleeps)
	}
	if total := clock.totalSlept(); total != time.Second {
		t.Fatalf("total slept = %v, want 1s", total)
	}
}

func TestWaitSplitsRequestsLargerThanBurst(t *testing.T) {
	l, clock := newFakeLimiter(t, 100)
	ctx := context.Background()

	// Burst is 100 bytes; 350 bytes need 3 extra 100-byte pieces plus a 50
	// byte piece: 1s + 1s + 0.5s after the free burst.
	if err := l.Wait(ctx, 350); err != nil {
		t.Fatalf("Wait(350): %v", err)
	}
	sleeps := clock.snapshot()
	want := []time.Duration{time.Second, time.Second, 500 * time.Millisecond}
	if len(sleeps) != len(want) {
		t.Fatalf("sleeps = %v, want %v", sleeps, want)
	}
	for i := range want {
		if sleeps[i] != want[i] {
			t.Fatalf("sleeps = %v, want %v", sleeps, want)
		}
	}
}

func TestWaitCapsAccumulatedTokensAtBurst(t *testing.T) {
	l, clock := newFakeLimiter(t, 1000)
	ctx := context.Background()

	if err := l.Wait(ctx, 1000); err != nil {
		t.Fatalf("Wait burst: %v", err)
	}
	// Idle for an hour: tokens must cap at one second of traffic (1000), so
	// the next 1000 bytes are free and byte 1001 waits only ~1ms.
	clock.advance(time.Hour)
	if err := l.Wait(ctx, 1000); err != nil {
		t.Fatalf("Wait after idle: %v", err)
	}
	if got := len(clock.snapshot()); got != 0 {
		t.Fatalf("capped burst caused %d sleeps, want 0", got)
	}
	if err := l.Wait(ctx, 1); err != nil {
		t.Fatalf("Wait 1: %v", err)
	}
	sleeps := clock.snapshot()
	if len(sleeps) != 1 || sleeps[0] != time.Millisecond {
		t.Fatalf("sleeps = %v, want [1ms]", sleeps)
	}
}

func TestWaitZeroOrNegativeIsNoop(t *testing.T) {
	l, clock := newFakeLimiter(t, 1)
	ctx := context.Background()
	if err := l.Wait(ctx, 0); err != nil {
		t.Fatalf("Wait(0): %v", err)
	}
	if err := l.Wait(ctx, -10); err != nil {
		t.Fatalf("Wait(-10): %v", err)
	}
	if got := len(clock.snapshot()); got != 0 {
		t.Fatalf("noop waits caused %d sleeps", got)
	}
}

func TestWaitHonoursCancellationBeforeAndDuringSleep(t *testing.T) {
	l, clock := newFakeLimiter(t, 100)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := l.Wait(ctx, 10); !errors.Is(err, context.Canceled) {
		t.Fatalf("Wait cancelled = %v, want context.Canceled", err)
	}
	if got := len(clock.snapshot()); got != 0 {
		t.Fatalf("cancelled wait caused %d sleeps", got)
	}

	// Cancel while sleeping: the sleeper reports the context error.
	ctx2, cancel2 := context.WithCancel(context.Background())
	l2, err := NewLimiter(Config{
		BytesPerSecond: 100,
		Now:            clock.Now,
		Sleep: func(context.Context, time.Duration) error {
			cancel2()
			return ctx2.Err()
		},
	})
	if err != nil || l2 == nil {
		t.Fatalf("NewLimiter = (%v, %v)", l2, err)
	}
	if err := l2.Wait(ctx2, 100); err != nil {
		t.Fatalf("burst Wait: %v", err)
	}
	if err := l2.Wait(ctx2, 50); !errors.Is(err, context.Canceled) {
		t.Fatalf("wait during sleep = %v, want context.Canceled", err)
	}
}

func TestWaitHandlesClockSteppingBackwards(t *testing.T) {
	l, clock := newFakeLimiter(t, 1000)
	ctx := context.Background()
	if err := l.Wait(ctx, 1000); err != nil {
		t.Fatalf("burst Wait: %v", err)
	}
	clock.set(clock.Now().Add(-time.Hour))
	if err := l.Wait(ctx, 100); err != nil {
		t.Fatalf("Wait after clock step back: %v", err)
	}
	sleeps := clock.snapshot()
	if len(sleeps) != 1 || sleeps[0] != 100*time.Millisecond {
		t.Fatalf("sleeps = %v, want [100ms]", sleeps)
	}
}

func TestReaderPacesAndPreservesContent(t *testing.T) {
	l, clock := newFakeLimiter(t, 1024)
	content := bytes.Repeat([]byte("abcd"), 1024) // 4096 bytes = 4 bursts
	reader := NewReader(context.Background(), bytes.NewReader(content), l)

	buf := make([]byte, 64*1024) // larger than MaxReadChunk
	n, err := reader.Read(buf)
	if err != nil && !errors.Is(err, io.EOF) {
		t.Fatalf("Read: %v", err)
	}
	if n != len(content) {
		t.Fatalf("Read returned %d bytes, want %d", n, len(content))
	}
	if !bytes.Equal(buf[:n], content) {
		t.Fatal("Read content mismatch")
	}
	// 4096 bytes at 1024 B/s with a full 1024-byte burst: 3 seconds.
	if total := clock.totalSlept(); total != 3*time.Second {
		t.Fatalf("total slept = %v, want 3s", total)
	}
}

func TestReaderCapsEachReadAtMaxReadChunk(t *testing.T) {
	l, _ := newFakeLimiter(t, 1<<30)
	src := bytes.NewReader(make([]byte, MaxReadChunk*3))
	reader := NewReader(context.Background(), src, l)
	buf := make([]byte, MaxReadChunk*4)
	n, err := reader.Read(buf)
	if err != nil && !errors.Is(err, io.EOF) {
		t.Fatalf("Read: %v", err)
	}
	if n != MaxReadChunk {
		t.Fatalf("Read returned %d bytes, want %d", n, MaxReadChunk)
	}
}

func TestReaderPropagatesSourceError(t *testing.T) {
	wantErr := errors.New("source boom")
	l, _ := newFakeLimiter(t, 1<<30)
	reader := NewReader(context.Background(), io.MultiReader(bytes.NewReader([]byte("abc")), errReader{err: wantErr}), l)
	buf := make([]byte, 16)
	if n, err := reader.Read(buf); err != nil || n != 3 || string(buf[:3]) != "abc" {
		t.Fatalf("first Read = (%d, %v), want (3, nil)", n, err)
	}
	if _, err := reader.Read(buf); !errors.Is(err, wantErr) {
		t.Fatalf("second Read error = %v, want %v", err, wantErr)
	}
}

func TestReaderSkipsSourceWhenContextDone(t *testing.T) {
	l, _ := newFakeLimiter(t, 100)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	var reads int
	src := readerFunc(func(p []byte) (int, error) {
		reads++
		return len(p), nil
	})
	reader := NewReader(ctx, src, l)
	buf := make([]byte, 8)
	if n, err := reader.Read(buf); n != 0 || !errors.Is(err, context.Canceled) {
		t.Fatalf("Read = (%d, %v), want (0, context.Canceled)", n, err)
	}
	if reads != 0 {
		t.Fatalf("source was read %d times after cancellation", reads)
	}
}

func TestReaderDiscardsBytesWhenWaitFails(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	var slept bool
	l, err := NewLimiter(Config{
		BytesPerSecond: 100,
		Now:            newFakeClock().Now,
		Sleep: func(ctx context.Context, d time.Duration) error {
			slept = true
			cancel()
			return ctx.Err()
		},
	})
	if err != nil || l == nil {
		t.Fatalf("NewLimiter = (%v, %v)", l, err)
	}
	if err := l.Wait(ctx, 100); err != nil {
		t.Fatalf("burst Wait: %v", err)
	}
	reader := NewReader(ctx, bytes.NewReader([]byte("0123456789")), l)
	buf := make([]byte, 16)
	n, err := reader.Read(buf)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("Read error = %v, want context.Canceled", err)
	}
	if n != 0 {
		t.Fatalf("Read returned %d bytes after cancelled wait, want 0", n)
	}
	if !slept {
		t.Fatal("limiter sleep was never invoked")
	}
}

func TestConcurrentWaitDoesNotOverAdmit(t *testing.T) {
	l, clock := newFakeLimiter(t, 1000) // 1000 bytes/s, burst 1000
	ctx := context.Background()
	const workers = 4
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			errs <- l.Wait(ctx, 1000)
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatalf("concurrent Wait: %v", err)
		}
	}
	// 4000 bytes total, 1000 free burst, so at least 3 seconds of tokens must
	// have been generated; contention may add extra sleeps but never less.
	total := clock.totalSlept()
	if total < 3*time.Second {
		t.Fatalf("total slept = %v, want at least 3s", total)
	}
	if total > 20*time.Second {
		t.Fatalf("total slept = %v, unexpectedly large", total)
	}
}

type errReader struct {
	err error
}

func (e errReader) Read([]byte) (int, error) { return 0, e.err }

type readerFunc func([]byte) (int, error)

func (f readerFunc) Read(p []byte) (int, error) { return f(p) }
