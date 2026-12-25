// Package ratelimit implements a bounded, in-process fixed-window request
// rate limiter used by the host file data plane (API_CONTRACT §1.10).
//
// A Limiter tracks request counts per key inside aligned time windows and
// reports the values needed for the X-RateLimit-* response headers and the
// Retry-After header on 429 responses. It is intentionally in-memory: counts
// are per host process and are lost on restart, matching the existing
// in-memory idempotency cache in internal/hostdata.
package ratelimit

import (
	"container/list"
	"errors"
	"sync"
	"time"
)

const (
	// DefaultMaxBuckets bounds the number of tracked keys when
	// Config.MaxBuckets is zero. When the limit is reached the oldest inserted
	// bucket is evicted so an attacker cannot grow the map without bound.
	DefaultMaxBuckets = 10_000
)

// Config configures a Limiter.
type Config struct {
	// Limit is the number of requests admitted per Window for one key. Zero
	// disables limiting (New returns a nil Limiter and a nil error, and a nil
	// Limiter is safe to use). Negative values are rejected.
	Limit int
	// Window is the fixed-window length. It must be positive when Limit > 0.
	Window time.Duration
	// MaxBuckets bounds how many keys are tracked at once (default
	// DefaultMaxBuckets). Oldest-inserted buckets are evicted when full.
	MaxBuckets int
	// Now returns the current time. Nil uses time.Now. It must be safe for
	// concurrent use.
	Now func() time.Time
}

// Decision is the outcome of a rate-limit check.
type Decision struct {
	// Allowed is true when the request may proceed.
	Allowed bool
	// Limit is the configured per-key allowance for the window.
	Limit int
	// Remaining is the smallest remaining allowance across the checked keys
	// after counting this request (never negative).
	Remaining int
	// ResetUnix is the Unix epoch second at which the current window resets.
	ResetUnix int64
	// RetryAfterSeconds is the minimum wait before retrying. It is 0 when the
	// request is allowed and at least 1 when rejected.
	RetryAfterSeconds int
}

type bucket struct {
	key     string
	start   int64 // window start in Unix nanoseconds
	count   int
	element *list.Element
}

// Limiter is a concurrency-safe fixed-window counter limiter. A nil *Limiter
// disables limiting and every check is allowed.
type Limiter struct {
	limit       int
	windowNanos int64
	maxBuckets  int
	now         func() time.Time

	mu      sync.Mutex
	buckets map[string]*bucket
	order   *list.List // front is the oldest insertion, back the newest
}

// New builds a limiter for the configured limit and window. A zero Limit
// returns (nil, nil) so callers can treat a nil *Limiter as "disabled".
func New(cfg Config) (*Limiter, error) {
	if cfg.Limit < 0 {
		return nil, errors.New("ratelimit: Limit must not be negative")
	}
	if cfg.Limit == 0 {
		return nil, nil
	}
	if cfg.Window <= 0 {
		return nil, errors.New("ratelimit: Window must be positive")
	}
	maxBuckets := cfg.MaxBuckets
	if maxBuckets <= 0 {
		maxBuckets = DefaultMaxBuckets
	}
	now := cfg.Now
	if now == nil {
		now = time.Now
	}
	return &Limiter{
		limit:       cfg.Limit,
		windowNanos: int64(cfg.Window),
		maxBuckets:  maxBuckets,
		now:         now,
		buckets:     make(map[string]*bucket),
		order:       list.New(),
	}, nil
}

// Limit returns the configured per-key limit (0 for a nil limiter).
func (l *Limiter) Limit() int {
	if l == nil {
		return 0
	}
	return l.limit
}

// Size returns the number of currently tracked buckets (0 for a nil limiter).
func (l *Limiter) Size() int {
	if l == nil {
		return 0
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.buckets)
}

// windowStart returns the Unix-nanosecond start of the aligned window that
// contains nanos, flooring toward negative infinity so pre-epoch clocks still
// align deterministically.
func (l *Limiter) windowStart(nanos int64) int64 {
	w := l.windowNanos
	if nanos >= 0 {
		return (nanos / w) * w
	}
	return -(((-nanos + w - 1) / w) * w)
}

// Check counts one request against every key atomically and returns a single
// decision for the request. If any key would exceed the limit the request is
// rejected; all checked keys are still counted so retries cannot bypass the
// other dimensions. When several keys are checked, Remaining reports the
// smallest remaining allowance (the tightest bucket).
//
// A nil limiter, or a call without keys, allows the request without consuming
// any bucket.
func (l *Limiter) Check(keys ...string) Decision {
	if l == nil {
		return Decision{Allowed: true}
	}
	nowNanos := l.now().UnixNano()

	l.mu.Lock()
	defer l.mu.Unlock()

	start := l.windowStart(nowNanos)
	resetNanos := start + l.windowNanos
	resetUnix := resetNanos / int64(time.Second)

	if len(keys) == 0 {
		return Decision{Allowed: true, Limit: l.limit, Remaining: l.limit, ResetUnix: resetUnix}
	}

	allowed := true
	remaining := l.limit
	for _, key := range keys {
		b := l.buckets[key]
		if b == nil || b.start != start {
			if b != nil {
				l.order.Remove(b.element)
				delete(l.buckets, key)
			}
			if len(l.buckets) >= l.maxBuckets {
				l.evictOldestLocked()
			}
			b = &bucket{key: key, start: start}
			b.element = l.order.PushBack(b)
			l.buckets[key] = b
		}
		b.count++
		left := l.limit - b.count
		if left < 0 {
			left = 0
		}
		if left < remaining {
			remaining = left
		}
		if b.count > l.limit {
			allowed = false
		}
	}

	decision := Decision{
		Allowed:   allowed,
		Limit:     l.limit,
		Remaining: remaining,
		ResetUnix: resetUnix,
	}
	if !allowed {
		wait := resetNanos - nowNanos
		if wait < 0 {
			wait = 0
		}
		seconds := int((wait + int64(time.Second) - 1) / int64(time.Second))
		if seconds < 1 {
			seconds = 1
		}
		decision.RetryAfterSeconds = seconds
	}
	return decision
}

// evictOldestLocked removes the oldest-inserted bucket. Callers hold l.mu.
func (l *Limiter) evictOldestLocked() {
	front := l.order.Front()
	if front == nil {
		return
	}
	if b, ok := front.Value.(*bucket); ok && b != nil {
		delete(l.buckets, b.key)
	}
	l.order.Remove(front)
}
