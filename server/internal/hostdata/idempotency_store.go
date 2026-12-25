package hostdata

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// Persistent idempotency store layout:
//
//	<dir>/<sha256(cache key)>.json     one completed response record
//	<dir>/.tmp-*                       in-flight atomic writes (removed on open)
//
// Records are JSON objects written with 0600 permissions via a temporary file
// and rename. They deliberately contain only the hashed cache key, the hashed
// raw request body, the HTTP status, the response body and the expiry instant;
// the raw cache key (which embeds the upload token jti and Idempotency-Key) is
// never written to disk. Corrupt, unknown-field, oversized or mismatching
// records are ignored on open and never fail host startup.
const (
	idempotencyRecordVersion  = 1
	maxIdempotencyRecordBytes = 128 * 1024
	maxIdempotencyBodyBytes   = 64 * 1024
	idempotencyTempPrefix     = ".tmp-"
	idempotencyRecordSuffix   = ".json"
)

// PersistentIdempotencyConfig configures the on-disk idempotency store opened
// by OpenPersistentIdempotencyCache. It mirrors the cache settings in
// hostdata.Config so a restarted host sees the same TTL and bound.
type PersistentIdempotencyConfig struct {
	// Dir is the directory holding response records. Required.
	Dir string
	// TTL is the lifetime of a stored response from the moment it is recorded
	// (default 24 hours when non-positive).
	TTL time.Duration
	// MaxEntries bounds the number of records kept (default 4096 when
	// non-positive). Older records closest to expiry are evicted first and
	// their files removed.
	MaxEntries int
	// Clock returns the current time; nil uses time.Now.
	Clock func() time.Time
}

type idempotencyRecord struct {
	Version     int       `json:"version"`
	KeyHash     string    `json:"keyHash"`
	RequestHash string    `json:"requestHash"`
	Status      int       `json:"status"`
	Body        []byte    `json:"body"`
	ExpiresAt   time.Time `json:"expiresAt"`
}

// idempotencyKeyHash returns the hex SHA-256 of a composite cache key. It is
// both the in-memory map key and the on-disk file name, so the raw key never
// has to be persisted to replay an entry after a restart.
func idempotencyKeyHash(key string) string {
	sum := sha256.Sum256([]byte(key))
	return hex.EncodeToString(sum[:])
}

// OpenPersistentIdempotencyCache opens (creating if needed) dir and loads the
// unexpired completed records previously written by finish. Expired records
// are removed; when more than MaxEntries unexpired records exist the ones
// closest to expiry are evicted and their files deleted. It returns an error
// only when the directory cannot be created or read.
func OpenPersistentIdempotencyCache(cfg PersistentIdempotencyConfig) (*IdempotencyCache, error) {
	dir := strings.TrimSpace(cfg.Dir)
	if dir == "" {
		return nil, errors.New("hostdata: persistent idempotency directory is required")
	}
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return nil, fmt.Errorf("hostdata: resolve persistent idempotency directory: %w", err)
	}
	if err := os.MkdirAll(absDir, 0o700); err != nil {
		return nil, fmt.Errorf("hostdata: create persistent idempotency directory: %w", err)
	}
	info, err := os.Stat(absDir)
	if err != nil {
		return nil, fmt.Errorf("hostdata: stat persistent idempotency directory: %w", err)
	}
	if !info.IsDir() {
		return nil, errors.New("hostdata: persistent idempotency path is not a directory")
	}
	now := cfg.Clock
	if now == nil {
		now = time.Now
	}
	cache := newIdempotencyCache(cfg.TTL, cfg.MaxEntries, now)
	cache.dir = absDir
	if err := cache.loadRecords(); err != nil {
		return nil, err
	}
	return cache, nil
}

// loadRecords restores completed entries from disk. It always keeps loading
// after an individual bad record: a single corrupt or unreadable file must
// never prevent the host from starting.
func (c *IdempotencyCache) loadRecords() error {
	entries, err := os.ReadDir(c.dir)
	if err != nil {
		return fmt.Errorf("hostdata: read persistent idempotency directory: %w", err)
	}
	now := c.now()
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() {
			continue
		}
		if strings.HasPrefix(name, idempotencyTempPrefix) {
			// Leftover from an interrupted atomic write; these files are
			// always ours and never referenced.
			_ = os.Remove(filepath.Join(c.dir, name))
			continue
		}
		keyHash, ok := parseIdempotencyRecordName(name)
		if !ok {
			// Unknown operator files are left untouched.
			continue
		}
		path := filepath.Join(c.dir, name)
		rec, ok := readIdempotencyRecord(path)
		if !ok {
			// Corrupt, oversized or unknown-schema record: ignore it so the
			// key executes again instead of replaying garbage.
			continue
		}
		if rec.KeyHash != keyHash || !now.Before(rec.ExpiresAt) {
			// Expired or self-inconsistent record: remove it. A record whose
			// embedded key hash does not match its file name can never be
			// looked up.
			_ = os.Remove(path)
			continue
		}
		requestHash, err := hex.DecodeString(rec.RequestHash)
		if err != nil || len(requestHash) != sha256.Size {
			continue
		}
		var hash [32]byte
		copy(hash[:], requestHash)
		body := append([]byte(nil), rec.Body...)
		c.entries[keyHash] = &idempotencyEntry{
			hash:      hash,
			status:    rec.Status,
			body:      body,
			expiresAt: rec.ExpiresAt.UTC(),
		}
	}
	c.enforceLoadedBound()
	return nil
}

// enforceLoadedBound trims a restored cache to maxEntries by dropping the
// entries closest to expiry first (the same order makeRoomLocked uses).
func (c *IdempotencyCache) enforceLoadedBound() {
	if len(c.entries) <= c.maxEntries {
		return
	}
	type loaded struct {
		keyHash   string
		expiresAt time.Time
	}
	all := make([]loaded, 0, len(c.entries))
	for keyHash, e := range c.entries {
		all = append(all, loaded{keyHash: keyHash, expiresAt: e.expiresAt})
	}
	sort.Slice(all, func(i, j int) bool {
		if all[i].expiresAt.Equal(all[j].expiresAt) {
			return all[i].keyHash < all[j].keyHash
		}
		return all[i].expiresAt.Before(all[j].expiresAt)
	})
	for len(c.entries) > c.maxEntries {
		victim := all[0]
		all = all[1:]
		delete(c.entries, victim.keyHash)
		c.removeRecord(victim.keyHash)
	}
}

func parseIdempotencyRecordName(name string) (string, bool) {
	if !strings.HasSuffix(name, idempotencyRecordSuffix) {
		return "", false
	}
	base := strings.TrimSuffix(name, idempotencyRecordSuffix)
	if len(base) != sha256.Size*2 {
		return "", false
	}
	for i := 0; i < len(base); i++ {
		ch := base[i]
		if (ch < '0' || ch > '9') && (ch < 'a' || ch > 'f') {
			return "", false
		}
	}
	return base, true
}

func readIdempotencyRecord(path string) (idempotencyRecord, bool) {
	var rec idempotencyRecord
	f, err := os.Open(path)
	if err != nil {
		return rec, false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxIdempotencyRecordBytes {
		return rec, false
	}
	raw, err := io.ReadAll(io.LimitReader(f, maxIdempotencyRecordBytes+1))
	if err != nil || len(raw) > maxIdempotencyRecordBytes {
		return rec, false
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&rec); err != nil {
		return idempotencyRecord{}, false
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		return idempotencyRecord{}, false
	}
	if rec.Version != idempotencyRecordVersion {
		return idempotencyRecord{}, false
	}
	if rec.Status < 200 || rec.Status >= 300 {
		return idempotencyRecord{}, false
	}
	if len(rec.Body) > maxIdempotencyBodyBytes {
		return idempotencyRecord{}, false
	}
	if len(rec.RequestHash) != sha256.Size*2 {
		return idempotencyRecord{}, false
	}
	if _, err := hex.DecodeString(rec.RequestHash); err != nil {
		return idempotencyRecord{}, false
	}
	if rec.ExpiresAt.IsZero() {
		return idempotencyRecord{}, false
	}
	return rec, true
}

// encodeIdempotencyRecord serializes a completed response. It reports false
// when the response is not cacheable on disk (non-2xx status, body too large
// or record larger than the read limit); the in-memory cache still replays it.
func encodeIdempotencyRecord(keyHash string, requestHash [32]byte, status int, body []byte, expiresAt time.Time) ([]byte, bool) {
	if status < 200 || status >= 300 || len(body) > maxIdempotencyBodyBytes {
		return nil, false
	}
	raw, err := json.Marshal(idempotencyRecord{
		Version:     idempotencyRecordVersion,
		KeyHash:     keyHash,
		RequestHash: hex.EncodeToString(requestHash[:]),
		Status:      status,
		Body:        body,
		ExpiresAt:   expiresAt.UTC(),
	})
	if err != nil || len(raw) > maxIdempotencyRecordBytes {
		return nil, false
	}
	return raw, true
}

// writeIdempotencyRecord atomically replaces path with data: it writes and
// syncs a 0600 temporary file in the same directory and renames it into place,
// so a crash can leave at most an orphan .tmp-* file, never a partial record.
func writeIdempotencyRecord(path string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), idempotencyTempPrefix)
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	remove := true
	defer func() {
		if remove {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	remove = false
	return nil
}
