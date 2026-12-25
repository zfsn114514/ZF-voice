package hostdata

import (
	"crypto/sha256"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// IdempotencyCache is a bounded, TTL cache for idempotent responses keyed by
// (scope, upload token jti, resource, Idempotency-Key). Identical concurrent
// requests are coalesced so only one execution creates a session; a reused
// key with a different raw request body yields idempotency_conflict.
//
// Entries are indexed by the SHA-256 hash of the composite cache key so the
// raw key (which embeds the upload token jti) is never persisted. By default
// the cache is process-local and lost on restart; when dir is non-empty
// (OpenPersistentIdempotencyCache) every completed response is also written to
// disk and reloaded on the next start, so a retried create/complete after a
// host restart replays the stored response instead of re-executing. Entries
// are bounded by maxEntries and expire after ttl.
type IdempotencyCache struct {
	ttl        time.Duration
	maxEntries int
	now        func() time.Time
	// dir is the optional on-disk record directory; empty keeps the cache
	// purely in memory.
	dir string

	mu      sync.Mutex
	entries map[string]*idempotencyEntry
}

// keyHash returns the map key for a composite cache key.
func (c *IdempotencyCache) keyHash(key string) string {
	return idempotencyKeyHash(key)
}

// recordPath returns the on-disk record path for a hashed key, or "" when the
// cache has no backing directory.
func (c *IdempotencyCache) recordPath(keyHash string) string {
	if c.dir == "" {
		return ""
	}
	return filepath.Join(c.dir, keyHash+idempotencyRecordSuffix)
}

// removeRecord deletes the on-disk record of keyHash when persistence is on.
// Removal failures are ignored: a stale record is expired or evicted again on
// the next open.
func (c *IdempotencyCache) removeRecord(keyHash string) {
	if path := c.recordPath(keyHash); path != "" {
		_ = os.Remove(path)
	}
}

func (c *IdempotencyCache) removeRecords(keyHashes []string) {
	for _, keyHash := range keyHashes {
		c.removeRecord(keyHash)
	}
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
	keyHash := c.keyHash(key)
	c.mu.Lock()
	now := c.now()
	var stale []string
	if e, ok := c.entries[keyHash]; ok {
		if e.pending {
			c.mu.Unlock()
			return idemClaim{kind: idemWait, wait: e.done}
		}
		if !now.Before(e.expiresAt) {
			delete(c.entries, keyHash)
			stale = append(stale, keyHash)
		} else if e.hash == hash {
			claim := idemClaim{kind: idemReplay, status: e.status, body: append([]byte(nil), e.body...)}
			c.mu.Unlock()
			return claim
		} else {
			c.mu.Unlock()
			return idemClaim{kind: idemConflict}
		}
	}
	stale = append(stale, c.makeRoomLocked(now)...)
	e := &idempotencyEntry{
		hash:      hash,
		pending:   true,
		done:      make(chan struct{}),
		expiresAt: now.Add(c.ttl),
	}
	c.entries[keyHash] = e
	c.mu.Unlock()
	// Disk cleanup happens outside the lock; failures only leave files that
	// are removed on the next open.
	c.removeRecords(stale)
	return idemClaim{kind: idemRun, key: keyHash, entry: e}
}

// finish publishes the result (ok=true) or releases the pending slot on
// failure (ok=false) and wakes every waiter. It must be called exactly once
// per idemRun claim.
//
// When the cache is backed by a directory, a successful result is persisted
// before waiters are released so the response can be replayed after a restart.
// Persistence is best-effort: a write failure leaves the in-memory replay
// intact and never fails the live request.
func (c *IdempotencyCache) finish(key string, e *idempotencyEntry, status int, body []byte, ok bool) {
	keyHash := c.keyHash(key)
	c.mu.Lock()
	var persistPath string
	var expiresAt time.Time
	if current, exists := c.entries[keyHash]; exists && current == e {
		if ok {
			e.pending = false
			e.status = status
			e.body = append([]byte(nil), body...)
			e.expiresAt = c.now().Add(c.ttl)
			persistPath = c.recordPath(keyHash)
			expiresAt = e.expiresAt
		} else {
			delete(c.entries, keyHash)
		}
	}
	requestHash := e.hash
	c.mu.Unlock()
	if persistPath != "" {
		if encoded, ok := encodeIdempotencyRecord(keyHash, requestHash, status, body, expiresAt); ok {
			_ = writeIdempotencyRecord(persistPath, encoded)
		}
	}
	close(e.done)
}

// makeRoomLocked evicts expired entries first and then the entry closest to
// expiry until the cache is below maxEntries. Pending entries are never
// evicted so waiters are always released. It returns the hashed keys of the
// evicted entries so the caller can delete their on-disk records after
// releasing the lock.
func (c *IdempotencyCache) makeRoomLocked(now time.Time) []string {
	if len(c.entries) < c.maxEntries {
		return nil
	}
	var evicted []string
	for keyHash, e := range c.entries {
		if !e.pending && !now.Before(e.expiresAt) {
			delete(c.entries, keyHash)
			evicted = append(evicted, keyHash)
		}
	}
	for len(c.entries) >= c.maxEntries {
		var oldestKey string
		var oldest *idempotencyEntry
		for keyHash, e := range c.entries {
			if e.pending {
				continue
			}
			if oldest == nil || e.expiresAt.Before(oldest.expiresAt) {
				oldest = e
				oldestKey = keyHash
			}
		}
		if oldest == nil {
			break
		}
		delete(c.entries, oldestKey)
		evicted = append(evicted, oldestKey)
	}
	return evicted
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
