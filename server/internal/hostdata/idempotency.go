package hostdata

import (
	"crypto/sha256"
	"net/http"
	"sync"
	"time"
)

// IdempotencyCache is a bounded, in-memory, TTL cache for idempotent responses
// keyed by (upload token jti, scope, resource, Idempotency-Key). Identical
// concurrent requests are coalesced so only one execution creates a session;
// a reused key with a different raw request body yields idempotency_conflict.
//
// The cache is deliberately process-local: it is lost on restart and is not
// shared between hosts. A retried create after a restart creates a new upload
// session (the previous one can be aborted or expires with its TTL). Entries
// are bounded by maxEntries and expire after ttl.
type IdempotencyCache struct {
	ttl        time.Duration
	maxEntries int
	now        func() time.Time

	mu      sync.Mutex
	entries map[string]*idempotencyEntry
}

type idempotencyEntry struct {
	hash      [32]byte
	pending   bool
	done      chan struct{}
	status    int
	body      []byte
	expiresAt time.Time
}

// NewIdempotencyCache creates a bounded idempotency cache using time.Now.
// Non-positive ttl or maxEntries values are replaced with defaults.
func NewIdempotencyCache(ttl time.Duration, maxEntries int) *IdempotencyCache {
	return newIdempotencyCache(ttl, maxEntries, time.Now)
}

func newIdempotencyCache(ttl time.Duration, maxEntries int, now func() time.Time) *IdempotencyCache {
	if ttl <= 0 {
		ttl = defaultIdempotencyTTL
	}
	if maxEntries <= 0 {
		maxEntries = defaultMaxIdempotency
	}
	if now == nil {
		now = time.Now
	}
	return &IdempotencyCache{
		ttl:        ttl,
		maxEntries: maxEntries,
		now:        now,
		entries:    make(map[string]*idempotencyEntry),
	}
}

type idemKind int

const (
	idemRun idemKind = iota
	idemReplay
	idemConflict
	idemWait
)

type idemClaim struct {
	kind   idemKind
	status int
	body   []byte
	wait   <-chan struct{}
	key    string
	entry  *idempotencyEntry
}

// acquire resolves a key to one of four actions: execute (this caller owns the
// entry), replay a stored response, report a conflict, or wait for an
// in-flight execution and retry.
func (c *IdempotencyCache) acquire(key string, hash [32]byte) idemClaim {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.now()
	if e, ok := c.entries[key]; ok {
		if e.pending {
			return idemClaim{kind: idemWait, wait: e.done}
		}
		if !now.Before(e.expiresAt) {
			delete(c.entries, key)
		} else if e.hash == hash {
			return idemClaim{kind: idemReplay, status: e.status, body: append([]byte(nil), e.body...)}
		} else {
			return idemClaim{kind: idemConflict}
		}
	}
	c.makeRoomLocked(now)
	e := &idempotencyEntry{
		hash:      hash,
		pending:   true,
		done:      make(chan struct{}),
		expiresAt: now.Add(c.ttl),
	}
	c.entries[key] = e
	return idemClaim{kind: idemRun, key: key, entry: e}
}

// finish publishes the result (ok=true) or releases the pending slot on
// failure (ok=false) and wakes every waiter. It must be called exactly once
// per idemRun claim.
func (c *IdempotencyCache) finish(key string, e *idempotencyEntry, status int, body []byte, ok bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if current, exists := c.entries[key]; exists && current == e {
		if ok {
			e.pending = false
			e.status = status
			e.body = append([]byte(nil), body...)
			e.expiresAt = c.now().Add(c.ttl)
		} else {
			delete(c.entries, key)
		}
	}
	close(e.done)
}

// makeRoomLocked evicts expired entries first and then the entry closest to
// expiry until the cache is below maxEntries. Pending entries are never
// evicted so waiters are always released.
func (c *IdempotencyCache) makeRoomLocked(now time.Time) {
	if len(c.entries) < c.maxEntries {
		return
	}
	for key, e := range c.entries {
		if !e.pending && !now.Before(e.expiresAt) {
			delete(c.entries, key)
		}
	}
	for len(c.entries) >= c.maxEntries {
		var oldestKey string
		var oldest *idempotencyEntry
		for key, e := range c.entries {
			if e.pending {
				continue
			}
			if oldest == nil || e.expiresAt.Before(oldest.expiresAt) {
				oldest = e
				oldestKey = key
			}
		}
		if oldest == nil {
			break
		}
		delete(c.entries, oldestKey)
	}
}

// runIdempotent executes fn at most once per (scope, token jti, resource,
// idempotency key) and replays the stored status/body for identical bodies.
func (h *handler) runIdempotent(
	w http.ResponseWriter,
	r *http.Request,
	reqID, scope, resource string,
	claims uploadClaims,
	idemKey string,
	rawBody []byte,
	execute func() (status int, body []byte, herr *httpError),
) {
	hash := sha256.Sum256(rawBody)
	key := scope + "\x00" + claims.ServerID + "\x00" + claims.Jti + "\x00" + resource + "\x00" + idemKey
	for {
		claim := h.idem.acquire(key, hash)
		switch claim.kind {
		case idemReplay:
			w.Header().Set(headerIdempotencyReplayed, "true")
			writeJSONBytes(w, claim.status, claim.body)
			return
		case idemConflict:
			writeHTTPError(w, reqID, &httpError{Code: "idempotency_conflict", Message: genericIdempotencyConflict})
			return
		case idemWait:
			select {
			case <-claim.wait:
				continue
			case <-r.Context().Done():
				writeHTTPError(w, reqID, &httpError{Code: "request_timeout", Message: "Request canceled while waiting for an idempotent response"})
				return
			}
		case idemRun:
			status, body, herr := runIdempotentExecute(execute)
			if herr != nil {
				h.idem.finish(key, claim.entry, 0, nil, false)
				writeHTTPError(w, reqID, herr)
				return
			}
			h.idem.finish(key, claim.entry, status, body, true)
			writeJSONBytes(w, status, body)
			return
		}
	}
}

func runIdempotentExecute(execute func() (int, []byte, *httpError)) (status int, body []byte, herr *httpError) {
	defer func() {
		if p := recover(); p != nil {
			status, body, herr = 0, nil, internalError()
		}
	}()
	return execute()
}
