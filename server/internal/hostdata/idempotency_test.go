package hostdata

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

func TestCreateIdempotencyReplayAndConflict(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+4096, testChunkSize)
	key := newTestUUID(t)
	body := createBody("report.pdf", "application/pdf", f.total, f.sha256Hex)

	rec1 := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec1.Code != http.StatusCreated {
		t.Fatalf("first create status = %d; body=%s", rec1.Code, rec1.Body.String())
	}
	assertStandardHeaders(t, rec1)
	if got := rec1.Header().Get("Idempotency-Replayed"); got != "" {
		t.Fatalf("first create Idempotency-Replayed = %q, want empty", got)
	}
	var first filetransfer.UploadSession
	decodeStrictJSON(t, rec1.Body.Bytes(), &first)

	// Same token + key + identical raw body replays the exact stored response.
	rec2 := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	if rec2.Code != http.StatusCreated {
		t.Fatalf("replay status = %d; body=%s", rec2.Code, rec2.Body.String())
	}
	assertStandardHeaders(t, rec2)
	if got := rec2.Header().Get("Idempotency-Replayed"); got != "true" {
		t.Fatalf("replay Idempotency-Replayed = %q, want true", got)
	}
	if rec2.Body.String() != rec1.Body.String() {
		t.Fatalf("replay body differs:\nfirst: %s\nreplay: %s", rec1.Body.String(), rec2.Body.String())
	}
	var replay filetransfer.UploadSession
	decodeStrictJSON(t, rec2.Body.Bytes(), &replay)
	if replay.UploadSessionID != first.UploadSessionID {
		t.Fatalf("replay session id = %q, want %q", replay.UploadSessionID, first.UploadSessionID)
	}

	// Same key with a different body is an idempotency conflict.
	different := createBody("other.pdf", "application/pdf", f.total, f.sha256Hex)
	rec3 := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, different))
	assertAPIError(t, rec3, http.StatusConflict, "idempotency_conflict")
	env.assertNoLeak(rec3, token)
	// Even a malformed different body conflicts before parsing.
	rec4 := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, []byte("not json")))
	assertAPIError(t, rec4, http.StatusConflict, "idempotency_conflict")

	// A different Idempotency-Key creates a new session.
	rec5 := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), body))
	if rec5.Code != http.StatusCreated {
		t.Fatalf("new key create status = %d; body=%s", rec5.Code, rec5.Body.String())
	}
	var other filetransfer.UploadSession
	decodeStrictJSON(t, rec5.Body.Bytes(), &other)
	if other.UploadSessionID == first.UploadSessionID {
		t.Fatal("different Idempotency-Key must create a new session")
	}
	if got := rec5.Header().Get("Idempotency-Replayed"); got != "" {
		t.Fatalf("new key must not replay, got header %q", got)
	}

	// A different token (new jti) uses a separate idempotency scope.
	freshToken := env.token(nil)
	rec6 := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", freshToken, key, body))
	if rec6.Code != http.StatusCreated {
		t.Fatalf("new token create status = %d; body=%s", rec6.Code, rec6.Body.String())
	}
	var fresh filetransfer.UploadSession
	decodeStrictJSON(t, rec6.Body.Bytes(), &fresh)
	if fresh.UploadSessionID == first.UploadSessionID {
		t.Fatal("different token jti must not replay another token's idempotent response")
	}
}

func TestCreateIdempotencyConcurrentSameBody(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+4096, testChunkSize)
	key := newTestUUID(t)
	body := createBody("report.pdf", "application/pdf", f.total, f.sha256Hex)

	const workers = 8
	results := make([]*httptestResponse, workers)
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
			results[idx] = &httptestResponse{code: rec.Code, header: rec.Header().Clone(), body: rec.Body.Bytes()}
		}(i)
	}
	wg.Wait()

	executions := 0
	var firstBody string
	for i, res := range results {
		if res.code != http.StatusCreated {
			t.Fatalf("worker %d status = %d; body=%s", i, res.code, res.body)
		}
		if res.header.Get("Idempotency-Replayed") == "true" {
			continue
		}
		executions++
		if firstBody == "" {
			firstBody = string(res.body)
		}
	}
	if executions != 1 {
		t.Fatalf("create executed %d times, want exactly 1", executions)
	}
	for i, res := range results {
		if string(res.body) != firstBody {
			t.Fatalf("worker %d body differs: %s vs %s", i, res.body, firstBody)
		}
	}
	entries, err := os.ReadDir(filepath.Join(env.root, "uploads"))
	if err != nil {
		t.Fatalf("read uploads dir: %v", err)
	}
	if len(entries) != 1 {
		t.Fatalf("upload session directories = %d, want 1", len(entries))
	}
}

type httptestResponse struct {
	code   int
	header http.Header
	body   []byte
}

func TestCreateIdempotencyConcurrentDifferentBodies(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+4096, testChunkSize)
	key := newTestUUID(t)
	bodyA := createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)
	bodyB := createBody("b.pdf", "application/pdf", f.total, f.sha256Hex)

	const workers = 6
	results := make([]*httptestResponse, workers)
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			body := bodyA
			if idx%2 == 1 {
				body = bodyB
			}
			rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
			results[idx] = &httptestResponse{code: rec.Code, header: rec.Header().Clone(), body: rec.Body.Bytes()}
		}(i)
	}
	wg.Wait()

	executions := 0
	successes := 0
	conflicts := 0
	var winnerID string
	for i, res := range results {
		switch res.code {
		case http.StatusCreated:
			successes++
			if res.header.Get("Idempotency-Replayed") != "true" {
				executions++
			}
			var session filetransfer.UploadSession
			decodeStrictJSON(t, res.body, &session)
			if winnerID == "" {
				winnerID = session.UploadSessionID
			} else if session.UploadSessionID != winnerID {
				t.Fatalf("worker %d got different session id %q vs %q", i, session.UploadSessionID, winnerID)
			}
		case http.StatusConflict:
			conflicts++
			var env decodedErrorEnvelope
			if err := json.Unmarshal(res.body, &env); err != nil || env.Error.Code != "idempotency_conflict" {
				t.Fatalf("worker %d conflict body = %s", i, res.body)
			}
		default:
			t.Fatalf("worker %d unexpected status %d body=%s", i, res.code, res.body)
		}
	}
	if executions != 1 || successes < 1 || conflicts < 1 || successes+conflicts != workers {
		t.Fatalf("executions=%d successes=%d conflicts=%d, want 1 execution and a mix", executions, successes, conflicts)
	}
	entries, err := os.ReadDir(filepath.Join(env.root, "uploads"))
	if err != nil {
		t.Fatalf("read uploads dir: %v", err)
	}
	if len(entries) != 1 {
		t.Fatalf("upload session directories = %d, want 1", len(entries))
	}
}

func TestCreateIdempotencyBoundedCache(t *testing.T) {
	env := newTestEnv(t, func(cfg *Config) { cfg.MaxIdempotencyEntries = 1 })
	token := env.token(nil)
	f := newTestFile(testChunkSize+10, testChunkSize)
	body := createBody("note.txt", "text/plain", f.total, f.sha256Hex)
	key1 := newTestUUID(t)
	key2 := newTestUUID(t)

	rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key1, body))
	if rec.Code != http.StatusCreated {
		t.Fatalf("create 1 status = %d; body=%s", rec.Code, rec.Body.String())
	}
	var first filetransfer.UploadSession
	decodeStrictJSON(t, rec.Body.Bytes(), &first)

	// A second key evicts the first cache entry (max entries = 1).
	rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key2, body))
	if rec.Code != http.StatusCreated {
		t.Fatalf("create 2 status = %d; body=%s", rec.Code, rec.Body.String())
	}

	// Reusing the evicted key executes again instead of replaying.
	rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key1, body))
	if rec.Code != http.StatusCreated {
		t.Fatalf("create 3 status = %d; body=%s", rec.Code, rec.Body.String())
	}
	var again filetransfer.UploadSession
	decodeStrictJSON(t, rec.Body.Bytes(), &again)
	if again.UploadSessionID == first.UploadSessionID {
		t.Fatal("evicted idempotency entry must not replay")
	}
	if got := rec.Header().Get("Idempotency-Replayed"); got != "" {
		t.Fatalf("Idempotency-Replayed = %q after eviction", got)
	}
}

func TestIdempotencyCacheTTLAndFailureRelease(t *testing.T) {
	clock := newFakeClock()
	cache := newIdempotencyCache(time.Hour, 4, clock.Now)
	hashA := [32]byte{1}
	hashB := [32]byte{2}

	claim := cache.acquire("k", hashA)
	if claim.kind != idemRun {
		t.Fatalf("first acquire kind = %v, want run", claim.kind)
	}
	// Unknown hash checks against pending entry wait for it; release wakes it.
	waiter := cache.acquire("k", hashB)
	if waiter.kind != idemWait {
		t.Fatalf("pending acquire kind = %v, want wait", waiter.kind)
	}
	cache.finish("k", claim.entry, 201, []byte(`{"ok":true}`), true)
	select {
	case <-waiter.wait:
	default:
		t.Fatal("waiter was not released")
	}
	replay := cache.acquire("k", hashA)
	if replay.kind != idemReplay || replay.status != 201 || string(replay.body) != `{"ok":true}` {
		t.Fatalf("replay claim = %+v", replay)
	}
	conflict := cache.acquire("k", hashB)
	if conflict.kind != idemConflict {
		t.Fatalf("conflict claim = %+v", conflict)
	}

	// After TTL expiry the entry is deleted and re-executed.
	clock.Advance(time.Hour)
	expired := cache.acquire("k", hashA)
	if expired.kind != idemRun {
		t.Fatalf("expired acquire kind = %v, want run", expired.kind)
	}
	// Failure releases the pending slot without storing a response.
	cache.finish("k", expired.entry, 0, nil, false)
	afterFailure := cache.acquire("k", hashA)
	if afterFailure.kind != idemRun {
		t.Fatalf("after failure acquire kind = %v, want run", afterFailure.kind)
	}
	cache.finish("k", afterFailure.entry, 200, []byte(`{}`), true)

	// Bounded eviction keeps the cache at maxEntries.
	small := newIdempotencyCache(time.Hour, 2, clock.Now)
	for i := 0; i < 5; i++ {
		key := []byte{byte('a' + i)}
		claim := small.acquire(string(key), hashA)
		if claim.kind != idemRun {
			t.Fatalf("insert %d kind = %v", i, claim.kind)
		}
		small.finish(string(key), claim.entry, 200, []byte(`{}`), true)
		clock.Advance(time.Second)
	}
	if len(small.entries) > 2 {
		t.Fatalf("cache entries = %d, want <= 2", len(small.entries))
	}
}

func TestCompleteIdempotencyKey(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+10, testChunkSize)
	session := env.mustCreate(token, newTestUUID(t), "note.txt", "text/plain", f)
	for i := len(f.chunks) - 1; i >= 0; i-- {
		env.mustPutChunk(token, session.UploadSessionID, i, f.chunks[i], f.hashes[i])
	}
	path := "/v1/host/uploads/" + session.UploadSessionID + "/complete"
	key := newTestUUID(t)
	body := completeBody("note.txt", "text/plain", f.total, f.sha256Hex)

	rec1 := env.do(env.jsonRequest(http.MethodPost, path, token, key, body))
	if rec1.Code != http.StatusOK {
		t.Fatalf("complete status = %d; body=%s", rec1.Code, rec1.Body.String())
	}
	var first filetransfer.UploadCompleteResult
	decodeStrictJSON(t, rec1.Body.Bytes(), &first)

	rec2 := env.do(env.jsonRequest(http.MethodPost, path, token, key, body))
	if rec2.Code != http.StatusOK {
		t.Fatalf("complete replay status = %d; body=%s", rec2.Code, rec2.Body.String())
	}
	if rec2.Header().Get("Idempotency-Replayed") != "true" {
		t.Fatalf("complete replay header = %q", rec2.Header().Get("Idempotency-Replayed"))
	}
	if rec2.Body.String() != rec1.Body.String() {
		t.Fatalf("complete replay body differs: %s vs %s", rec2.Body.String(), rec1.Body.String())
	}

	// Same key with different body is idempotency_conflict.
	rec3 := env.do(env.jsonRequest(http.MethodPost, path, token, key, completeBody("note.txt", "text/plain", f.total+1, f.sha256Hex)))
	assertAPIError(t, rec3, http.StatusConflict, "idempotency_conflict")

	// New token (new jti, new cache scope) still benefits from the engine's
	// parameter-based idempotent completion.
	freshToken := env.token(nil)
	rec4 := env.do(env.jsonRequest(http.MethodPost, path, freshToken, key, body))
	if rec4.Code != http.StatusOK {
		t.Fatalf("fresh token complete status = %d; body=%s", rec4.Code, rec4.Body.String())
	}
	if rec4.Header().Get("Idempotency-Replayed") != "" {
		t.Fatalf("fresh token should not hit another scope's cache")
	}
	var retry filetransfer.UploadCompleteResult
	decodeStrictJSON(t, rec4.Body.Bytes(), &retry)
	if retry != first {
		t.Fatalf("engine idempotent complete = %+v, want %+v", retry, first)
	}
}
