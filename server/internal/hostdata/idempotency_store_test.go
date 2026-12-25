package hostdata

import (
	"crypto/sha256"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

// persistentIdempotencyDir returns a directory under root used as the
// idempotency store, matching how host.Run wires it under the data volume.
func persistentIdempotencyDir(root string) string {
	return filepath.Join(root, "idempotency")
}

func listRecordFiles(t *testing.T, dir string) []string {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read idempotency dir: %v", err)
	}
	var names []string
	for _, entry := range entries {
		if strings.HasSuffix(entry.Name(), idempotencyRecordSuffix) {
			names = append(names, entry.Name())
		}
	}
	return names
}

func TestPersistentIdempotencyReplaysCreateAfterRestart(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	dir := persistentIdempotencyDir(root)
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	mutate := func(cfg *Config) { cfg.IdempotencyDir = dir }
	first := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	token := first.token(nil)
	f := newTestFile(testChunkSize+8, testChunkSize)
	key := newTestUUID(t)
	body := createBody("report.pdf", "application/pdf", f.total, f.sha256Hex)

	rec1 := first.do(first.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec1.Code != http.StatusCreated {
		t.Fatalf("first create status = %d; body=%s", rec1.Code, rec1.Body.String())
	}
	if got := rec1.Header().Get("Idempotency-Replayed"); got != "" {
		t.Fatalf("first create Idempotency-Replayed = %q, want empty", got)
	}
	var session filetransfer.UploadSession
	decodeStrictJSON(t, rec1.Body.Bytes(), &session)

	// Exactly one record file and no leftover atomic-write temp files.
	if names := listRecordFiles(t, dir); len(names) != 1 {
		t.Fatalf("record files after create = %v, want 1", names)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read idempotency dir: %v", err)
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), idempotencyTempPrefix) {
			t.Fatalf("leftover temp file %q after create", entry.Name())
		}
	}

	// Simulate a host restart: a brand-new handler (and cache) opened over
	// the same directory must replay the stored 201 response.
	second := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	rec2 := second.do(second.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec2.Code != http.StatusCreated {
		t.Fatalf("replay after restart status = %d; body=%s", rec2.Code, rec2.Body.String())
	}
	assertStandardHeaders(t, rec2)
	if got := rec2.Header().Get("Idempotency-Replayed"); got != "true" {
		t.Fatalf("replay after restart Idempotency-Replayed = %q, want true", got)
	}
	if rec2.Body.String() != rec1.Body.String() {
		t.Fatalf("replay body differs after restart:\nfirst: %s\nreplay: %s", rec1.Body.String(), rec2.Body.String())
	}
	var replayed filetransfer.UploadSession
	decodeStrictJSON(t, rec2.Body.Bytes(), &replayed)
	if replayed.UploadSessionID != session.UploadSessionID {
		t.Fatalf("replayed session id = %q, want %q", replayed.UploadSessionID, session.UploadSessionID)
	}
	if names := listRecordFiles(t, dir); len(names) != 1 {
		t.Fatalf("record files after replay = %v, want 1", names)
	}

	// A different body with the same key still conflicts after the restart.
	rec3 := second.do(second.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key,
		createBody("other.pdf", "application/pdf", f.total, f.sha256Hex)))
	assertAPIError(t, rec3, http.StatusConflict, "idempotency_conflict")
	second.assertNoLeak(rec3, token)

	// A new key still executes and persists its own record.
	rec4 := second.do(second.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), body))
	if rec4.Code != http.StatusCreated {
		t.Fatalf("new key status = %d; body=%s", rec4.Code, rec4.Body.String())
	}
	if got := rec4.Header().Get("Idempotency-Replayed"); got != "" {
		t.Fatalf("new key must not replay, got %q", got)
	}
	var other filetransfer.UploadSession
	decodeStrictJSON(t, rec4.Body.Bytes(), &other)
	if other.UploadSessionID == session.UploadSessionID {
		t.Fatal("new key must create a new session")
	}
	if names := listRecordFiles(t, dir); len(names) != 2 {
		t.Fatalf("record files after new key = %v, want 2", names)
	}
}

func TestPersistentIdempotencyReplaysCompleteAfterRestart(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	dir := persistentIdempotencyDir(root)
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	mutate := func(cfg *Config) { cfg.IdempotencyDir = dir }
	first := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	token := first.token(nil)
	f := newTestFile(testChunkSize+10, testChunkSize)
	session := first.mustCreate(token, newTestUUID(t), "note.txt", "text/plain", f)
	for i := len(f.chunks) - 1; i >= 0; i-- {
		first.mustPutChunk(token, session.UploadSessionID, i, f.chunks[i], f.hashes[i])
	}
	path := "/v1/host/uploads/" + session.UploadSessionID + "/complete"
	key := newTestUUID(t)
	body := completeBody("note.txt", "text/plain", f.total, f.sha256Hex)

	rec1 := first.do(first.jsonRequest(http.MethodPost, path, token, key, body))
	if rec1.Code != http.StatusOK {
		t.Fatalf("complete status = %d; body=%s", rec1.Code, rec1.Body.String())
	}
	var result filetransfer.UploadCompleteResult
	decodeStrictJSON(t, rec1.Body.Bytes(), &result)

	second := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	rec2 := second.do(second.jsonRequest(http.MethodPost, path, token, key, body))
	if rec2.Code != http.StatusOK {
		t.Fatalf("complete replay status = %d; body=%s", rec2.Code, rec2.Body.String())
	}
	if got := rec2.Header().Get("Idempotency-Replayed"); got != "true" {
		t.Fatalf("complete replay after restart header = %q, want true", got)
	}
	if rec2.Body.String() != rec1.Body.String() {
		t.Fatalf("complete replay body differs: %s vs %s", rec2.Body.String(), rec1.Body.String())
	}

	// Same key with a different body conflicts after the restart.
	rec3 := second.do(second.jsonRequest(http.MethodPost, path, token, key,
		completeBody("note.txt", "text/plain", f.total+1, f.sha256Hex)))
	assertAPIError(t, rec3, http.StatusConflict, "idempotency_conflict")
}

func TestPersistentIdempotencyExpiresAcrossRestart(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	dir := persistentIdempotencyDir(root)
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	mutate := func(cfg *Config) {
		cfg.IdempotencyDir = dir
		cfg.IdempotencyTTL = time.Minute
	}
	first := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	token := first.token(nil)
	f := newTestFile(testChunkSize+4, testChunkSize)
	key := newTestUUID(t)
	body := createBody("note.txt", "text/plain", f.total, f.sha256Hex)

	rec1 := first.do(first.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec1.Code != http.StatusCreated {
		t.Fatalf("create status = %d; body=%s", rec1.Code, rec1.Body.String())
	}
	var initial filetransfer.UploadSession
	decodeStrictJSON(t, rec1.Body.Bytes(), &initial)
	if names := listRecordFiles(t, dir); len(names) != 1 {
		t.Fatalf("record files after create = %v, want 1", names)
	}

	// The token lives 900 seconds, so the record TTL of one minute expires
	// while the same retried request is still authorized.
	clock.Advance(2 * time.Minute)
	second := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	if names := listRecordFiles(t, dir); len(names) != 0 {
		t.Fatalf("expired record files after open = %v, want none", names)
	}
	rec2 := second.do(second.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec2.Code != http.StatusCreated {
		t.Fatalf("create after expiry status = %d; body=%s", rec2.Code, rec2.Body.String())
	}
	if got := rec2.Header().Get("Idempotency-Replayed"); got != "" {
		t.Fatalf("expired record must not replay, got %q", got)
	}
	var fresh filetransfer.UploadSession
	decodeStrictJSON(t, rec2.Body.Bytes(), &fresh)
	if fresh.UploadSessionID == initial.UploadSessionID {
		t.Fatal("expired idempotency record must execute a new session")
	}
	if names := listRecordFiles(t, dir); len(names) != 1 {
		t.Fatalf("record files after new create = %v, want 1", names)
	}
}

func TestPersistentIdempotencyIgnoresBadRecords(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	dir := persistentIdempotencyDir(root)
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	mutate := func(cfg *Config) { cfg.IdempotencyDir = dir }
	first := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	token := first.token(nil)
	f := newTestFile(testChunkSize+8, testChunkSize)
	key := newTestUUID(t)
	body := createBody("report.pdf", "application/pdf", f.total, f.sha256Hex)
	rec1 := first.do(first.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec1.Code != http.StatusCreated {
		t.Fatalf("create status = %d; body=%s", rec1.Code, rec1.Body.String())
	}
	var session filetransfer.UploadSession
	decodeStrictJSON(t, rec1.Body.Bytes(), &session)

	// Record the valid record's file name before planting bad files.
	validRecords := listRecordFiles(t, dir)
	if len(validRecords) != 1 {
		t.Fatalf("record files after create = %v, want 1", validRecords)
	}
	// Plant bad files around the valid record.
	corruptName := strings.Repeat("0", 64) + idempotencyRecordSuffix
	mismatchName := strings.Repeat("1", 64) + idempotencyRecordSuffix
	oversizedName := strings.Repeat("2", 64) + idempotencyRecordSuffix
	unknownFieldName := strings.Repeat("3", 64) + idempotencyRecordSuffix
	tempName := idempotencyTempPrefix + "leftover"
	unknownName := "operator-notes.txt"
	write := func(name string, data []byte) string {
		t.Helper()
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Fatalf("write %s: %v", name, err)
		}
		return path
	}
	write(corruptName, []byte("{not json"))
	write(unknownFieldName, []byte(`{"version":1,"keyHash":"`+strings.TrimSuffix(unknownFieldName, idempotencyRecordSuffix)+`","requestHash":"`+strings.Repeat("a", 64)+`","status":200,"body":"","expiresAt":"2999-01-01T00:00:00Z","extra":true}`))
	oversizedPath := write(oversizedName, []byte(strings.Repeat("x", maxIdempotencyRecordBytes+1)))
	unknownPath := write(unknownName, []byte("keep me"))
	tempPath := write(tempName, []byte("partial"))
	// A structurally valid record copied under another file name embeds a
	// keyHash that does not match that name; it can never be looked up and
	// must be removed on open.
	validRaw, err := os.ReadFile(filepath.Join(dir, validRecords[0]))
	if err != nil {
		t.Fatalf("read valid record: %v", err)
	}
	mismatchPath := write(mismatchName, validRaw)

	// Opening over the polluted directory must succeed and keep the valid
	// record usable.
	second := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	rec2 := second.do(second.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec2.Code != http.StatusCreated {
		t.Fatalf("replay status = %d; body=%s", rec2.Code, rec2.Body.String())
	}
	if got := rec2.Header().Get("Idempotency-Replayed"); got != "true" {
		t.Fatalf("valid record after polluted open Idempotency-Replayed = %q, want true", got)
	}
	if rec2.Body.String() != rec1.Body.String() {
		t.Fatalf("valid record replay body differs: %s vs %s", rec2.Body.String(), rec1.Body.String())
	}

	// The mismatched record and the leftover temp file are removed; corrupt,
	// oversized and unknown operator files are left untouched.
	if _, err := os.Stat(mismatchPath); !os.IsNotExist(err) {
		t.Fatalf("mismatched record still present (err=%v)", err)
	}
	if _, err := os.Stat(tempPath); !os.IsNotExist(err) {
		t.Fatalf("leftover temp file still present (err=%v)", err)
	}
	for _, untouched := range []string{oversizedPath, unknownPath, filepath.Join(dir, corruptName), filepath.Join(dir, unknownFieldName)} {
		if _, err := os.Stat(untouched); err != nil {
			t.Fatalf("file %s should be left untouched: %v", filepath.Base(untouched), err)
		}
	}
}

func TestPersistentIdempotencyEvictsRecordFiles(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	dir := persistentIdempotencyDir(root)
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	mutate := func(cfg *Config) {
		cfg.IdempotencyDir = dir
		cfg.MaxIdempotencyEntries = 2
	}
	first := newTestEnvFrom(t, clock, engine, root, testUploadSecret, mutate)
	token := first.token(nil)
	f := newTestFile(testChunkSize+8, testChunkSize)
	body := createBody("note.txt", "text/plain", f.total, f.sha256Hex)
	key1, key2, key3 := newTestUUID(t), newTestUUID(t), newTestUUID(t)
	for _, key := range []string{key1, key2, key3} {
		rec := first.do(first.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
		if rec.Code != http.StatusCreated {
			t.Fatalf("create status = %d; body=%s", rec.Code, rec.Body.String())
		}
		clock.Advance(time.Second)
	}
	if names := listRecordFiles(t, dir); len(names) != 2 {
		t.Fatalf("record files after 3 creates with bound 2 = %v, want 2", names)
	}

	// Re-opening with a smaller bound trims the restored set to the entries
	// closest to expiry and deletes the evicted files.
	restarted := newTestEnvFrom(t, clock, engine, root, testUploadSecret, func(cfg *Config) {
		cfg.IdempotencyDir = dir
		cfg.MaxIdempotencyEntries = 1
	})
	if names := listRecordFiles(t, dir); len(names) != 1 {
		t.Fatalf("record files after reopen with bound 1 = %v, want 1", names)
	}
	// key2 was evicted when key3 was recorded; key3 survived both trims.
	rec3 := restarted.do(restarted.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key3, body))
	if got := rec3.Header().Get("Idempotency-Replayed"); got != "true" {
		t.Fatalf("key3 replay after reopen header = %q, want true", got)
	}
	rec2 := restarted.do(restarted.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key2, body))
	if rec2.Code != http.StatusCreated {
		t.Fatalf("key2 create status = %d; body=%s", rec2.Code, rec2.Body.String())
	}
	if got := rec2.Header().Get("Idempotency-Replayed"); got != "" {
		t.Fatalf("evicted key2 must not replay, got %q", got)
	}
	if names := listRecordFiles(t, dir); len(names) != 1 {
		t.Fatalf("record files after key2 create with bound 1 = %v, want 1", names)
	}
}

func TestPersistentIdempotencyRecordsHideKeyMaterial(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	dir := persistentIdempotencyDir(root)
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	env := newTestEnvFrom(t, clock, engine, root, testUploadSecret, func(cfg *Config) { cfg.IdempotencyDir = dir })
	claims := env.uploadClaimsFor(nil)
	token := signUploadClaims(t, testUploadSecret, claims)
	f := newTestFile(testChunkSize+8, testChunkSize)
	key := newTestUUID(t)
	body := createBody("report.pdf", "application/pdf", f.total, f.sha256Hex)
	rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec.Code != http.StatusCreated {
		t.Fatalf("create status = %d; body=%s", rec.Code, rec.Body.String())
	}

	names := listRecordFiles(t, dir)
	if len(names) != 1 {
		t.Fatalf("record files = %v, want 1", names)
	}
	path := filepath.Join(dir, names[0])
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read record: %v", err)
	}
	text := string(raw)
	for _, secret := range []string{key, claims.Jti, token, testUploadSecret} {
		if strings.Contains(text, secret) {
			t.Fatalf("record file leaks %q: %s", secret, text)
		}
	}
	if strings.Contains(text, `"key"`) {
		t.Fatalf("record file must not contain a raw key field: %s", text)
	}
	var stored idempotencyRecord
	if err := json.Unmarshal(raw, &stored); err != nil {
		t.Fatalf("decode record: %v", err)
	}
	if stored.KeyHash != strings.TrimSuffix(names[0], idempotencyRecordSuffix) {
		t.Fatalf("stored keyHash = %q, want file name base", stored.KeyHash)
	}
	if filepath.Base(path) != idempotencyKeyHash(mapKeyForTest(env, key, claims))+idempotencyRecordSuffix {
		t.Fatalf("record file name %q does not match sha256(cache key)", names[0])
	}
	if runtime.GOOS != "windows" {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatalf("stat record: %v", err)
		}
		if perm := info.Mode().Perm(); perm != 0o600 {
			t.Fatalf("record file permissions = %o, want 0600", perm)
		}
	}
}

// mapKeyForTest reconstructs the composite cache key runIdempotent uses for a
// create request so the test can assert the on-disk file name is its SHA-256.
func mapKeyForTest(env *testEnv, idemKey string, claims uploadClaims) string {
	// Create uses resource "" (see uploads.go runIdempotent call).
	return idempotencyScopeCreate + "\x00" + env.serverID + "\x00" + claims.Jti + "\x00" + "\x00" + idemKey
}

func TestPersistentIdempotencyRejectsUnusableDirectory(t *testing.T) {
	root := t.TempDir()
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	notADir := filepath.Join(root, "idempotency-file")
	if err := os.WriteFile(notADir, []byte("x"), 0o600); err != nil {
		t.Fatalf("write file: %v", err)
	}
	_, err = NewHandler(Config{
		Engine:            engine,
		ServerID:          testServerID,
		UploadTokenSecret: testUploadSecret,
		IdempotencyDir:    notADir,
	})
	if err == nil || !strings.Contains(err.Error(), "persistent idempotency") {
		t.Fatalf("NewHandler with file IdempotencyDir error = %v, want persistent idempotency error", err)
	}
	if _, err := OpenPersistentIdempotencyCache(PersistentIdempotencyConfig{}); err == nil {
		t.Fatal("OpenPersistentIdempotencyCache with empty Dir must fail")
	}
	if _, err := OpenPersistentIdempotencyCache(PersistentIdempotencyConfig{Dir: "  "}); err == nil {
		t.Fatal("OpenPersistentIdempotencyCache with blank Dir must fail")
	}
	// An explicit Idempotency cache still wins over IdempotencyDir.
	clock := newFakeClock()
	explicit := newIdempotencyCache(time.Hour, 4, clock.Now)
	handler, err := NewHandler(Config{
		Engine:            engine,
		ServerID:          testServerID,
		UploadTokenSecret: testUploadSecret,
		Clock:             clock.Now,
		Idempotency:       explicit,
		IdempotencyDir:    notADir,
	})
	if err != nil {
		t.Fatalf("NewHandler with explicit Idempotency cache: %v", err)
	}
	if handler == nil {
		t.Fatal("NewHandler returned nil handler")
	}
}

func TestPersistentIdempotencySurvivesWriteFailure(t *testing.T) {
	clock := newFakeClock()
	dir := filepath.Join(t.TempDir(), "idempotency")
	cache, err := OpenPersistentIdempotencyCache(PersistentIdempotencyConfig{
		Dir:        dir,
		TTL:        time.Hour,
		MaxEntries: 4,
		Clock:      clock.Now,
	})
	if err != nil {
		t.Fatalf("OpenPersistentIdempotencyCache: %v", err)
	}
	hash := sha256.Sum256([]byte(`{"json":true}`))
	claim := cache.acquire("create-key", hash)
	if claim.kind != idemRun {
		t.Fatalf("first acquire kind = %v, want run", claim.kind)
	}
	// Pending executions are not persisted: a crash mid-request must not
	// leave a replayable record of an unfinished execution.
	if names := listRecordFiles(t, dir); len(names) != 0 {
		t.Fatalf("record files while pending = %v, want none", names)
	}

	// Break the backing directory so the record write fails; the live handler
	// must still replay from memory and waiters must still be released.
	if err := os.RemoveAll(dir); err != nil {
		t.Fatalf("remove idempotency dir: %v", err)
	}
	if err := os.WriteFile(dir, []byte("not a directory"), 0o600); err != nil {
		t.Fatalf("replace idempotency dir with file: %v", err)
	}
	waiter := cache.acquire("create-key", sha256.Sum256([]byte(`{"json":false}`)))
	if waiter.kind != idemWait {
		t.Fatalf("pending acquire kind = %v, want wait", waiter.kind)
	}
	cache.finish("create-key", claim.entry, http.StatusCreated, []byte(`{"ok":true}`), true)
	select {
	case <-waiter.wait:
	default:
		t.Fatal("waiter was not released after finish")
	}
	replay := cache.acquire("create-key", hash)
	if replay.kind != idemReplay || replay.status != http.StatusCreated || string(replay.body) != `{"ok":true}` {
		t.Fatalf("in-memory replay after write failure = %+v", replay)
	}
	conflict := cache.acquire("create-key", sha256.Sum256([]byte(`{"json":false}`)))
	if conflict.kind != idemConflict {
		t.Fatalf("conflict after write failure = %+v", conflict)
	}
	// A failed execution releases the pending slot without persisting anything.
	failing := cache.acquire("other-key", hash)
	if failing.kind != idemRun {
		t.Fatalf("other-key acquire kind = %v, want run", failing.kind)
	}
	cache.finish("other-key", failing.entry, 0, nil, false)
	if again := cache.acquire("other-key", hash); again.kind != idemRun {
		t.Fatalf("after failure acquire kind = %v, want run", again.kind)
	}
}
