// Package bandwidth implements an in-process token-bucket byte-rate limiter
// used by the host file data plane to enforce upload and download bandwidth
// limits.
//
// One Limiter is shared by every stream moving in the same direction so
// concurrent transfers compete for one sustained rate instead of each getting
// the full configured bandwidth. Wait consumes tokens before bytes are handed
// to the peer, which applies backpressure without buffering more than one
// bounded read chunk per stream.
package bandwidth

import (
	"context"
	"errors"
	"io"
	"math"
	"sync"
	"time"
)

const (
	// MaxReadChunk bounds how many bytes a throttled Reader asks from its
	// source per Read call so token accounting stays fine-grained.
	MaxReadChunk = 32 * 1024
	// maxBurstBytes caps the bucket capacity. A bucket starts full and holds
	// at most one second of traffic (capped here), so short bursts pass
	// immediately while sustained throughput matches BytesPerSecond.
	maxBurstBytes = 64 * 1024 * 1024
)

// Config configures a Limiter.
type Config struct {
	// BytesPerSecond is the sustained aggregate rate in bytes per second.
	// Zero disables limiting (NewLimiter returns a nil Limiter and a nil
	// error). Negative values are rejected.
	BytesPerSecond int64
	// Now returns the current time. Nil uses time.Now. It must be safe for
	// concurrent use.
	Now func() time.Time
	// Sleep blocks for d or until ctx is done. Nil uses a context-aware timer.
	// It exists so tests can advance a fake clock deterministically.
	Sleep func(ctx context.Context, d time.Duration) error
}

// Limiter is a concurrency-safe token bucket measured in bytes. A nil
// *Limiter is valid and never blocks.
type Limiter struct {
	rate  float64
	burst float64
	now   func() time.Time
	sleep func(ctx context.Context, d time.Duration) error

	mu     sync.Mutex
	tokens float64
	last   time.Time
}

// NewLimiter builds a limiter for the configured rate. A zero rate returns
// (nil, nil) so callers can treat a nil *Limiter as "unlimited".
func NewLimiter(cfg Config) (*Limiter, error) {
	if cfg.BytesPerSecond < 0 {
		return nil, errors.New("bandwidth: BytesPerSecond must not be negative")
	}
	if cfg.BytesPerSecond == 0 {
		return nil, nil
	}
	now := cfg.Now
	if now == nil {
		now = time.Now
	}
	sleep := cfg.Sleep
	if sleep == nil {
		sleep = sleepWithContext
	}
	rate := float64(cfg.BytesPerSecond)
	burst := math.Min(rate, float64(maxBurstBytes))
	if burst < 1 {
		burst = 1
	}
	l := &Limiter{
		rate:   rate,
		burst:  burst,
		now:    now,
		sleep:  sleep,
		tokens: burst,
		last:   now(),
	}
	return l, nil
}

// Rate returns the configured sustained bytes per second (0 when nil).
func (l *Limiter) Rate() int64 {
	if l == nil {
		return 0
	}
	return int64(math.Round(l.rate))
}

// Wait blocks until n bytes may be transferred under the configured rate, or
// until ctx is done. Requests larger than the bucket capacity are split into
// capacity-sized pieces. A nil limiter returns immediately.
func (l *Limiter) Wait(ctx context.Context, n int) error {
	if l == nil || n <= 0 {
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	remaining := float64(n)
	for remaining > 0 {
		if err := ctx.Err(); err != nil {
			return err
		}
		piece := remaining
		if piece > l.burst {
			piece = l.burst
		}
		if err := l.waitPiece(ctx, piece); err != nil {
			return err
		}
		remaining -= piece
	}
	return nil
}

func (l *Limiter) waitPiece(ctx context.Context, n float64) error {
	for {
		l.mu.Lock()
		now := l.now()
		if now.Before(l.last) {
			// The clock stepped backwards (or a test reset it). Restart
			// accumulation from the new time instead of stalling forever.
			l.last = now
		} else if elapsed := now.Sub(l.last); elapsed > 0 {
			l.tokens += elapsed.Seconds() * l.rate
			if l.tokens > l.burst {
				l.tokens = l.burst
			}
			l.last = now
		}
		if l.tokens >= n {
			l.tokens -= n
			l.mu.Unlock()
			return nil
		}
		deficit := n - l.tokens
		l.mu.Unlock()

		wait := time.Duration(math.Ceil(deficit / l.rate * float64(time.Second)))
		if wait < time.Millisecond {
			// Guarantee forward progress for sub-millisecond remainders
			// instead of busy-looping on a zero-duration timer.
			wait = time.Millisecond
		}
		if err := l.sleep(ctx, wait); err != nil {
			return err
		}
	}
}

func sleepWithContext(ctx context.Context, d time.Duration) error {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}

// Reader paces reads from an underlying reader through a shared Limiter.
//
// It reads at most MaxReadChunk bytes per call and waits for bandwidth tokens
// before returning those bytes to the caller. When the wait is cancelled the
// already-read bytes are discarded and Read reports the context error; the
// caller is expected to abort the request.
type Reader struct {
	ctx     context.Context
	src     io.Reader
	limiter *Limiter
}

// NewReader wraps r with limiter. A nil limiter or nil reader returns r
// unchanged.
func NewReader(ctx context.Context, r io.Reader, limiter *Limiter) io.Reader {
	if r == nil || limiter == nil {
		return r
	}
	if ctx == nil {
		ctx = context.Background()
	}
	return &Reader{ctx: ctx, src: r, limiter: limiter}
}

// Read implements io.Reader.
func (t *Reader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if err := t.ctx.Err(); err != nil {
		return 0, err
	}
	if len(p) > MaxReadChunk {
		p = p[:MaxReadChunk]
	}
	n, err := t.src.Read(p)
	if n > 0 {
		if werr := t.limiter.Wait(t.ctx, n); werr != nil {
			return 0, werr
		}
	}
	return n, err
}
