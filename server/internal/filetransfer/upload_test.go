package filetransfer

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const emptyFileSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

func TestCreateSessionDefaultsAndPersistence(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)

	req := defaultCreateRequest()
	req.Filename = "报告 2026.pdf"
	req.ChunkSize = 0 // use engine default 8 MiB
	session := createSessionOK(t, e, req)

	if !IsUUIDv7(session.UploadSessionID) {
		t.Fatalf("uploadSessionId %q is not UUIDv7", session.UploadSessionID)
	}
	if session.ServerID != testServerID || session.ChannelID != testChannelID || session.UploaderID != testUploaderID {
		t.Fatalf("identifiers not echoed: %+v", session)
	}
	if session.Status != StatusActive || session.MaxBytes != MaxUploadBytes || session.ChunkSize != DefaultChunkSize {
		t.Fatalf("unexpected defaults: %+v", session)
	}
	if session.TotalBytes != nil || session.UploadedBytes != 0 || len(session.ReceivedChunkIndexes) != 0 {
		t.Fatalf("fresh session state wrong: %+v", session)
	}
	if session.CreatedAt != "2026-12-25T10:00:00.000Z" || session.ExpiresAt != "2026-12-26T10:00:00.000Z" {
		t.Fatalf("timestamps = %q .. %q, want fixed RFC3339 UTC with 24h TTL", session.CreatedAt, session.ExpiresAt)
	}

	// The session file is self-describing and stored inside the temporary dir.
	raw, err := os.ReadFile(e.sessionFile(session.UploadSessionID))
	if err != nil {
		t.Fatalf("read session.json: %v", err)
	}
	var onDisk map[string]any
	if err := json.Unmarshal(raw, &onDisk); err != nil {
		t.Fatalf("decode session.json: %v", err)
	}
	for _, key := range []string{"formatVersion", "uploadSessionId", "serverId", "channelId", "uploaderId", "filename", "mimeType", "status", "maxBytes", "chunkSize", "totalBytes", "uploadedBytes", "chunks", "createdAt", "expiresAt"} {
		if _, ok := onDisk[key]; !ok {
			t.Fatalf("session.json missing self-describing key %q: %s", key, raw)
		}
	}
	if onDisk["formatVersion"].(float64) != formatVersion || onDisk["filename"] != "报告 2026.pdf" {
		t.Fatalf("unexpected persisted session: %s", raw)
	}

	// Contract JSON shape: camelCase fields, totalBytes:null and [] for indexes.
	encoded, err := json.Marshal(session)
	if err != nil {
		t.Fatalf("marshal session: %v", err)
	}
	var shape map[string]json.RawMessage
	if err := json.Unmarshal(encoded, &shape); err != nil {
		t.Fatalf("decode session json: %v", err)
	}
	if strings.TrimSpace(string(shape["totalBytes"])) != "null" {
		t.Fatalf("totalBytes JSON = %s, want null", shape["totalBytes"])
	}
	if strings.TrimSpace(string(shape["receivedChunkIndexes"])) != "[]" {
		t.Fatalf("receivedChunkIndexes JSON = %s, want []", shape["receivedChunkIndexes"])
	}
	for _, key := range []string{"uploadSessionId", "serverId", "channelId", "uploaderId", "status", "maxBytes", "chunkSize", "uploadedBytes", "createdAt", "expiresAt"} {
		if _, ok := shape[key]; !ok {
			t.Fatalf("session JSON missing %q: %s", key, encoded)
		}
	}

	// Config defaults and request overrides.
	e2 := newTestEngine(t, "", clock, func(cfg *Config) {
		cfg.ChunkSize = MinChunkSize
		cfg.SessionTTL = 2 * time.Hour
	})
	s2 := createSessionOK(t, e2, defaultCreateRequest())
	if s2.ChunkSize != MinChunkSize || s2.ExpiresAt != "2026-12-25T12:00:00.000Z" {
		t.Fatalf("config defaults not applied: %+v", s2)
	}
	req3 := defaultCreateRequest()
	req3.ChunkSize = MaxChunkSize
	req3.TTL = 30 * time.Minute
	s3 := createSessionOK(t, e2, req3)
	if s3.ChunkSize != MaxChunkSize || s3.ExpiresAt != "2026-12-25T10:30:00.000Z" {
		t.Fatalf("request overrides not applied: %+v", s3)
	}
}

func TestNewEngineRejectsInvalidConfig(t *testing.T) {
	if _, err := NewEngine(Config{}); err == nil {
		t.Fatal("NewEngine with empty RootDir succeeded")
	}
	if _, err := NewEngine(Config{RootDir: t.TempDir(), ChunkSize: MinChunkSize - 1}); err == nil {
		t.Fatal("NewEngine accepted chunk size below 1 MiB")
	}
	if _, err := NewEngine(Config{RootDir: t.TempDir(), ChunkSize: MaxChunkSize + 1}); err == nil {
		t.Fatal("NewEngine accepted chunk size above 16 MiB")
	}
	if _, err := NewEngine(Config{RootDir: t.TempDir(), SessionTTL: -time.Second}); err == nil {
		t.Fatal("NewEngine accepted negative TTL")
	}
}

func TestCreateSessionValidationErrors(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)

	cases := []struct {
		label string
		edit  func(*CreateRequest)
		code  string
	}{
		{"bad server id", func(r *CreateRequest) { r.ServerID = "server-1" }, CodeValidationError},
		{"bad channel id", func(r *CreateRequest) { r.ChannelID = "not-a-uuid" }, CodeValidationError},
		{"bad uploader id", func(r *CreateRequest) { r.UploaderID = strings.ToUpper(testUploaderID) }, CodeValidationError},
		{"negative total", func(r *CreateRequest) { r.TotalBytes = int64Ptr(-1) }, CodeValidationError},
		{"over 5GB", func(r *CreateRequest) { r.TotalBytes = int64Ptr(MaxUploadBytes + 1) }, CodePayloadTooLarge},
		{"chunk too small", func(r *CreateRequest) { r.ChunkSize = MinChunkSize - 1 }, CodeValidationError},
		{"chunk too big", func(r *CreateRequest) { r.ChunkSize = MaxChunkSize + 1 }, CodeValidationError},
		{"negative ttl", func(r *CreateRequest) { r.TTL = -time.Minute }, CodeValidationError},
		{"bad sha uppercase", func(r *CreateRequest) { r.SHA256Hex = strings.Repeat("A", 64) }, CodeValidationError},
		{"bad sha short", func(r *CreateRequest) { r.SHA256Hex = "abcd" }, CodeValidationError},
		{"traversal filename", func(r *CreateRequest) { r.Filename = "../evil.pdf" }, CodeValidationError},
		{"reserved filename", func(r *CreateRequest) { r.Filename = "CON.pdf" }, CodeValidationError},
		{"mime mismatch", func(r *CreateRequest) { r.MimeType = "image/png" }, CodeUnsupportedMediaType},
		{"disallowed mime", func(r *CreateRequest) { r.MimeType = "image/svg+xml"; r.Filename = "x.svg" }, CodeUnsupportedMediaType},
	}
	for _, tc := range cases {
		req := defaultCreateRequest()
		tc.edit(&req)
		_, err := e.CreateSession(context.Background(), req)
		if CodeOf(err) != tc.code {
			t.Fatalf("%s: code = %q, want %q (err=%v)", tc.label, CodeOf(err), tc.code, err)
		}
	}
	if len(e.sessions) != 0 {
		t.Fatalf("invalid requests created %d sessions", len(e.sessions))
	}

	// More than 597 chunks at the chosen chunk size is rejected up front.
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(MaxChunkCount*MinChunkSize + 1)
	_, err := e.CreateSession(context.Background(), req)
	requireCode(t, err, CodePayloadTooLarge)

	// Unknown session ids report not_found.
	if _, err := e.GetSession(context.Background(), newTestUUID(t)); CodeOf(err) != CodeNotFound {
		t.Fatalf("unknown session code = %q", CodeOf(err))
	}
	if _, err := e.GetSession(context.Background(), "bogus"); CodeOf(err) != CodeNotFound {
		t.Fatalf("malformed session id code = %q", CodeOf(err))
	}
	if err := e.Abort(context.Background(), newTestUUID(t)); CodeOf(err) != CodeNotFound {
		t.Fatalf("abort unknown code = %q", CodeOf(err))
	}
}

func TestChunkedUploadHappyPathAndComplete(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	total := int64(2*chunkSize + 1234)

	req := defaultCreateRequest()
	req.Filename = "报告 2026.pdf"
	req.TotalBytes = nil // unknown at creation
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID

	var uploaded int64
	for i := 0; i < 3; i++ {
		size := expectedChunkSize(total, chunkSize, i)
		res, err := writeChunkPattern(e, id, i, size)
		if err != nil {
			t.Fatalf("chunk %d: %v", i, err)
		}
		uploaded += size
		if res.ChunkIndex != i || res.ChunkSizeBytes != size || res.UploadedBytes != uploaded {
			t.Fatalf("chunk %d result = %+v, want uploaded=%d", i, res, uploaded)
		}
	}
	// Duplicate chunk is an idempotent success and does not double count.
	dup, err := writeChunkPattern(e, id, 1, chunkSize)
	if err != nil {
		t.Fatalf("duplicate chunk: %v", err)
	}
	if dup.UploadedBytes != uploaded || dup.ChunkSizeBytes != chunkSize {
		t.Fatalf("duplicate result = %+v", dup)
	}

	progress, err := e.GetSession(context.Background(), id)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if progress.Status != StatusActive || progress.UploadedBytes != uploaded {
		t.Fatalf("progress = %+v", progress)
	}
	if len(progress.ReceivedChunkIndexes) != 3 || progress.ReceivedChunkIndexes[0] != 0 || progress.ReceivedChunkIndexes[1] != 1 || progress.ReceivedChunkIndexes[2] != 2 {
		t.Fatalf("receivedChunkIndexes = %v", progress.ReceivedChunkIndexes)
	}
	if progress.TotalBytes != nil {
		t.Fatalf("totalBytes = %d, want nil until completion", *progress.TotalBytes)
	}

	expectedSHA := patternFileSHA256(total, chunkSize)
	result := completeOK(t, e, id, CompleteRequest{
		TotalBytes: int64Ptr(total),
		SHA256Hex:  expectedSHA,
		Filename:   "报告 2026.pdf",
		MimeType:   "application/pdf",
	})
	if !IsUUIDv7(result.AttachmentID) {
		t.Fatalf("attachmentId %q is not UUIDv7", result.AttachmentID)
	}
	if result.SizeBytes != total || result.SHA256Hex != expectedSHA || result.MimeType != "application/pdf" || result.Filename != "报告 2026.pdf" {
		t.Fatalf("complete result = %+v", result)
	}
	if result.CommittedAt != "2026-12-25T10:00:00.000Z" {
		t.Fatalf("committedAt = %q", result.CommittedAt)
	}

	// Committed object matches the assembled pattern byte for byte.
	assertObjectMatchesPattern(t, e.objectPath(result.AttachmentID), total, chunkSize)

	// Temporary chunks are deleted once committed.
	if _, err := os.Stat(e.chunksDir(id)); !os.IsNotExist(err) {
		t.Fatalf("chunks dir still exists after complete: %v", err)
	}
	if _, err := os.Stat(e.stagingPath(id)); !os.IsNotExist(err) {
		t.Fatalf("staging file still exists after complete: %v", err)
	}

	// Attachment metadata is exposed without the internal storage key.
	ah := e.attachmentHandleFor(result.AttachmentID)
	if ah == nil {
		t.Fatal("attachment missing from engine index")
	}
	pub := ah.record.public()
	encoded, err := json.Marshal(pub)
	if err != nil {
		t.Fatalf("marshal attachment: %v", err)
	}
	if bytes.Contains(encoded, []byte("storageKey")) || bytes.Contains(encoded, []byte("objects/")) {
		t.Fatalf("public attachment leaks storage key: %s", encoded)
	}
	for _, key := range []string{"attachmentId", "serverId", "channelId", "uploaderId", "filename", "mimeType", "sizeBytes", "sha256Hex", "createdAt"} {
		if !bytes.Contains(encoded, []byte(`"`+key+`"`)) {
			t.Fatalf("attachment JSON missing %q: %s", key, encoded)
		}
	}

	// Session converged to completed and is idempotent for retries.
	progress, err = e.GetSession(context.Background(), id)
	if err != nil {
		t.Fatalf("GetSession after complete: %v", err)
	}
	if progress.Status != StatusCompleted || progress.UploadedBytes != total || len(progress.ReceivedChunkIndexes) != 3 {
		t.Fatalf("completed session snapshot = %+v", progress)
	}
	retry := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: expectedSHA, Filename: "报告 2026.pdf", MimeType: "application/pdf"})
	if retry != result {
		t.Fatalf("idempotent complete result = %+v, want %+v", retry, result)
	}
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: strings.Repeat("0", 64)})
	requireCode(t, err, CodeConflict)
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(total + 1), SHA256Hex: expectedSHA})
	requireCode(t, err, CodeConflict)

	// Writes and aborts after completion are conflicts.
	_, err = writeChunkPattern(e, id, 0, chunkSize)
	requireCode(t, err, CodeConflict)
	requireCode(t, e.Abort(context.Background(), id), CodeConflict)
}

func assertObjectMatchesPattern(t *testing.T, objectPath string, total, chunkSize int64) {
	t.Helper()
	f, err := os.Open(objectPath)
	if err != nil {
		t.Fatalf("open object: %v", err)
	}
	defer f.Close()
	buf := make([]byte, 40*1024)
	var offset int64
	for index := 0; ; index++ {
		size := expectedChunkSize(total, chunkSize, index)
		if size == 0 {
			break
		}
		r := newPatternReader(index, size)
		for {
			n, rerr := r.Read(buf)
			if n > 0 {
				got := make([]byte, n)
				if _, ferr := io.ReadFull(f, got); ferr != nil {
					t.Fatalf("object short read at offset %d: %v", offset, ferr)
				}
				if !bytes.Equal(got, buf[:n]) {
					t.Fatalf("object content mismatch at offset %d", offset)
				}
				offset += int64(n)
			}
			if rerr == io.EOF {
				break
			}
			if rerr != nil {
				t.Fatalf("pattern reader: %v", rerr)
			}
		}
	}
	if extra := make([]byte, 1); true {
		if n, err := f.Read(extra); n != 0 || (err != nil && err != io.EOF) {
			t.Fatalf("object has trailing bytes or read error: n=%d err=%v", n, err)
		}
	}
}

func TestZeroByteUpload(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)

	// Known zero total: complete directly without chunks. text/plain has no
	// binary signature requirement; zero-byte binary types are rejected by
	// signature validation.
	req := defaultCreateRequest()
	req.Filename = "empty.txt"
	req.MimeType = "text/plain"
	req.TotalBytes = int64Ptr(0)
	session := createSessionOK(t, e, req)
	if session.TotalBytes == nil || *session.TotalBytes != 0 {
		t.Fatalf("totalBytes = %v, want 0", session.TotalBytes)
	}
	// A zero-byte session has no valid chunk index.
	_, err := writeChunkPattern(e, session.UploadSessionID, 0, 1)
	requireCode(t, err, CodePayloadTooLarge)

	result := completeOK(t, e, session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})
	if result.SizeBytes != 0 || result.SHA256Hex != emptyFileSHA256 {
		t.Fatalf("zero-byte result = %+v", result)
	}
	info, err := os.Stat(e.objectPath(result.AttachmentID))
	if err != nil || info.Size() != 0 {
		t.Fatalf("zero-byte object stat = %v, %v", info, err)
	}

	// Unknown total created as zero at completion.
	req2 := defaultCreateRequest()
	req2.Filename = "empty.txt"
	req2.MimeType = "text/plain"
	session2 := createSessionOK(t, e, req2)
	result2 := completeOK(t, e, session2.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})
	if result2.SizeBytes != 0 {
		t.Fatalf("unknown-total zero-byte result = %+v", result2)
	}
	// Completing with only the hash and no totalBytes is rejected.
	req3 := defaultCreateRequest()
	session3 := createSessionOK(t, e, req3)
	_, err = e.Complete(context.Background(), session3.UploadSessionID, CompleteRequest{SHA256Hex: emptyFileSHA256})
	requireCode(t, err, CodeValidationError)
}

func TestBoundarySizesExactlyChunkAndPlusOne(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize

	for _, total := range []int64{chunkSize, chunkSize + 1} {
		req := defaultCreateRequest()
		req.TotalBytes = int64Ptr(total)
		session := createSessionOK(t, e, req)
		expectedSHA := uploadAllChunks(t, e, session.UploadSessionID, total, chunkSize)
		progress, err := e.GetSession(context.Background(), session.UploadSessionID)
		if err != nil {
			t.Fatalf("GetSession: %v", err)
		}
		wantChunks := int((total + chunkSize - 1) / chunkSize)
		if len(progress.ReceivedChunkIndexes) != wantChunks || progress.UploadedBytes != total {
			t.Fatalf("total=%d progress = %+v", total, progress)
		}
		result := completeOK(t, e, session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: expectedSHA})
		if result.SizeBytes != total || result.SHA256Hex != expectedSHA {
			t.Fatalf("total=%d result = %+v", total, result)
		}
	}
}

func TestChunkRejections(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	total := int64(2 * chunkSize)
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID

	// Oversized body (chunkSize+1 bytes) is rejected while streaming.
	oversize := newPatternReader(0, chunkSize+1)
	_, err := e.WriteChunk(context.Background(), id, 0, patternChunkSHA256(0, chunkSize+1), oversize)
	requireCode(t, err, CodePayloadTooLarge)

	// Short non-final chunk is rejected.
	_, err = e.WriteChunk(context.Background(), id, 0, patternChunkSHA256(0, chunkSize-1), newPatternReader(0, chunkSize-1))
	requireCode(t, err, CodeValidationError)

	// Empty chunk body is rejected.
	_, err = e.WriteChunk(context.Background(), id, 0, patternChunkSHA256(0, 0), bytes.NewReader(nil))
	requireCode(t, err, CodeValidationError)

	// Index bounds and malformed headers.
	_, err = e.WriteChunk(context.Background(), id, -1, patternChunkSHA256(0, 1), newPatternReader(0, 1))
	requireCode(t, err, CodeValidationError)
	_, err = writeChunkPattern(e, id, 597, 1)
	requireCode(t, err, CodePayloadTooLarge)
	// index 2 lies beyond totalBytes (offset 2*chunkSize >= total).
	_, err = writeChunkPattern(e, id, 2, 1)
	requireCode(t, err, CodePayloadTooLarge)
	_, err = e.WriteChunk(context.Background(), id, 0, "not-a-sha", newPatternReader(0, chunkSize))
	requireCode(t, err, CodeValidationError)
	_, err = e.WriteChunk(context.Background(), id, 0, strings.Repeat("A", 64), newPatternReader(0, chunkSize))
	requireCode(t, err, CodeValidationError)
	_, err = e.WriteChunk(context.Background(), id, 0, patternChunkSHA256(0, chunkSize), nil)
	requireCode(t, err, CodeValidationError)

	// None of the rejected writes changed state or left temporary files.
	progress, err := e.GetSession(context.Background(), id)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if progress.UploadedBytes != 0 || len(progress.ReceivedChunkIndexes) != 0 {
		t.Fatalf("state changed after rejected chunks: %+v", progress)
	}
	entries, err := os.ReadDir(e.chunksDir(id))
	if err != nil {
		t.Fatalf("read chunks dir: %v", err)
	}
	if len(entries) != 0 {
		t.Fatalf("temporary chunk files left behind: %v", entries)
	}

	// Unknown session id.
	_, err = writeChunkPattern(e, newTestUUID(t), 0, 1)
	requireCode(t, err, CodeNotFound)
}

func TestDuplicateChunkIdempotencyAndConflict(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	total := int64(2 * chunkSize)
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID

	first, err := writeChunkPattern(e, id, 0, chunkSize)
	if err != nil {
		t.Fatalf("first write: %v", err)
	}
	second, err := writeChunkPattern(e, id, 0, chunkSize)
	if err != nil {
		t.Fatalf("duplicate write: %v", err)
	}
	if first != second {
		t.Fatalf("duplicate result %+v != first %+v", second, first)
	}
	// Same index with a different chunk digest conflicts, even with valid data.
	_, err = e.WriteChunk(context.Background(), id, 0, patternChunkSHA256(5, chunkSize), newPatternReader(5, chunkSize))
	requireCode(t, err, CodeConflict)
	// Same data but wrong header hash conflicts with the recorded digest.
	_, err = e.WriteChunk(context.Background(), id, 0, strings.Repeat("0", 64), newPatternReader(0, chunkSize))
	requireCode(t, err, CodeConflict)

	progress, err := e.GetSession(context.Background(), id)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if progress.UploadedBytes != chunkSize || len(progress.ReceivedChunkIndexes) != 1 || progress.ReceivedChunkIndexes[0] != 0 {
		t.Fatalf("progress after duplicates = %+v", progress)
	}
}

func TestChunkDigestMismatchAndRetry(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(chunkSize)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID

	goodHash := patternChunkSHA256(0, chunkSize)
	badHash := "0" + goodHash[1:]
	if badHash == goodHash {
		badHash = "1" + goodHash[1:]
	}
	_, err := e.WriteChunk(context.Background(), id, 0, badHash, newPatternReader(0, chunkSize))
	requireCode(t, err, CodeConflict)
	// Body that hashes to something other than the declared digest is rejected too.
	_, err = e.WriteChunk(context.Background(), id, 0, goodHash, newPatternReader(4, chunkSize))
	requireCode(t, err, CodeConflict)

	progress, err := e.GetSession(context.Background(), id)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if progress.UploadedBytes != 0 || len(progress.ReceivedChunkIndexes) != 0 {
		t.Fatalf("mismatched chunk was recorded: %+v", progress)
	}
	entries, err := os.ReadDir(e.chunksDir(id))
	if err != nil {
		t.Fatalf("read chunks dir: %v", err)
	}
	if len(entries) != 0 {
		t.Fatalf("rejected chunk left files: %v", entries)
	}

	if _, err := e.WriteChunk(context.Background(), id, 0, goodHash, newPatternReader(0, chunkSize)); err != nil {
		t.Fatalf("retry with correct digest: %v", err)
	}
	result := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: goodHash})
	if result.SHA256Hex != goodHash {
		t.Fatalf("result hash = %q", result.SHA256Hex)
	}
}

func TestOutOfOrderAndUnknownTotalCompletion(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize

	// Case 1: unknown total, a shorter final chunk at index 3 establishes the
	// implied total; missing lower chunks may still arrive afterwards.
	req := defaultCreateRequest()
	req.Filename = "notes.txt"
	req.MimeType = "text/plain"
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID
	finalSize := int64(500)
	total := int64(3*chunkSize) + finalSize
	if _, err := writeChunkPattern(e, id, 1, chunkSize); err != nil {
		t.Fatalf("chunk 1: %v", err)
	}
	if _, err := writeChunkPattern(e, id, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	if _, err := writeChunkPattern(e, id, 3, finalSize); err != nil {
		t.Fatalf("final chunk 3: %v", err)
	}
	progress, err := e.GetSession(context.Background(), id)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if progress.TotalBytes != nil {
		t.Fatalf("client-declared totalBytes should remain null until completion, got %d", *progress.TotalBytes)
	}
	// Even though a shorter final chunk implies the end of the file, completion
	// must supply totalBytes explicitly when it was unknown at creation.
	expectedSHA := patternFileSHA256(total, chunkSize)
	_, err = e.Complete(context.Background(), id, CompleteRequest{SHA256Hex: expectedSHA})
	requireCode(t, err, CodeValidationError)
	// Index 4 is beyond the implied end; a second short chunk conflicts.
	_, err = writeChunkPattern(e, id, 4, 10)
	requireCode(t, err, CodePayloadTooLarge)
	_, err = writeChunkPattern(e, id, 2, 10)
	requireCode(t, err, CodeConflict)
	if _, err := writeChunkPattern(e, id, 2, chunkSize); err != nil {
		t.Fatalf("chunk 2 after final chunk: %v", err)
	}
	// Wrong total at completion is a precondition failure.
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(total - 1), SHA256Hex: expectedSHA})
	requireCode(t, err, CodePreconditionFailed)
	result := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: expectedSHA})
	if result.SizeBytes != total || result.Filename != "notes.txt" || result.MimeType != "text/plain" {
		t.Fatalf("result = %+v", result)
	}
	assertObjectMatchesPattern(t, e.objectPath(result.AttachmentID), total, chunkSize)

	// Case 2: unknown total with only full chunks requires totalBytes at
	// completion; once supplied it must match what was uploaded.
	req2 := defaultCreateRequest()
	req2.Filename = "notes.txt"
	req2.MimeType = "text/plain"
	session2 := createSessionOK(t, e, req2)
	id2 := session2.UploadSessionID
	if _, err := writeChunkPattern(e, id2, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	if _, err := writeChunkPattern(e, id2, 1, chunkSize); err != nil {
		t.Fatalf("chunk 1: %v", err)
	}
	sha2 := patternFileSHA256(2*chunkSize, chunkSize)
	_, err = e.Complete(context.Background(), id2, CompleteRequest{SHA256Hex: sha2})
	requireCode(t, err, CodeValidationError)
	_, err = e.Complete(context.Background(), id2, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: sha2})
	requireCode(t, err, CodePreconditionFailed)
	result2 := completeOK(t, e, id2, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: sha2})
	if result2.SizeBytes != 2*chunkSize {
		t.Fatalf("result2 = %+v", result2)
	}

	// Case 3: unknown total where a lower-index partial chunk is rejected once
	// a higher-index partial has established the final chunk.
	req3 := defaultCreateRequest()
	req3.Filename = "notes.txt"
	req3.MimeType = "text/plain"
	session3 := createSessionOK(t, e, req3)
	id3 := session3.UploadSessionID
	if _, err := writeChunkPattern(e, id3, 2, 50); err != nil {
		t.Fatalf("partial chunk 2: %v", err)
	}
	_, err = writeChunkPattern(e, id3, 0, 10)
	requireCode(t, err, CodeConflict)
	if _, err := writeChunkPattern(e, id3, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0 after partial: %v", err)
	}
	if _, err := writeChunkPattern(e, id3, 1, chunkSize); err != nil {
		t.Fatalf("chunk 1 after partial: %v", err)
	}
	total3 := int64(2*chunkSize) + 50
	result3 := completeOK(t, e, id3, CompleteRequest{TotalBytes: int64Ptr(total3), SHA256Hex: patternFileSHA256(total3, chunkSize)})
	if result3.SizeBytes != total3 {
		t.Fatalf("result3 = %+v", result3)
	}
}

func TestCompleteValidationErrors(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(2 * chunkSize)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID
	sha := patternFileSHA256(2*chunkSize, chunkSize)

	// Incomplete upload.
	if _, err := writeChunkPattern(e, id, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	_, err := e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: sha})
	requireCode(t, err, CodePreconditionFailed)

	// All chunks present, but the declared full-file digest is wrong.
	if _, err := writeChunkPattern(e, id, 1, chunkSize); err != nil {
		t.Fatalf("chunk 1: %v", err)
	}
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: strings.Repeat("a", 64)})
	requireCode(t, err, CodePreconditionFailed)
	if _, err := os.Stat(e.stagingPath(id)); !os.IsNotExist(err) {
		t.Fatalf("staging file left after digest mismatch: %v", err)
	}
	if len(e.attachments) != 0 {
		t.Fatalf("failed completion published %d attachments", len(e.attachments))
	}
	progress, err := e.GetSession(context.Background(), id)
	if err != nil || progress.Status != StatusActive {
		t.Fatalf("session after failed completion = %+v, err=%v", progress, err)
	}

	// Metadata mismatch, missing or malformed digest, wrong total.
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: sha, Filename: "other.pdf"})
	requireCode(t, err, CodePreconditionFailed)
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: sha, MimeType: "text/plain"})
	requireCode(t, err, CodePreconditionFailed)
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize)})
	requireCode(t, err, CodeValidationError)
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: "XYZ"})
	requireCode(t, err, CodeValidationError)
	_, err = e.Complete(context.Background(), id, CompleteRequest{TotalBytes: int64Ptr(2*chunkSize + 1), SHA256Hex: sha})
	requireCode(t, err, CodePreconditionFailed)

	// Retrying with correct parameters succeeds (chunks survived the failures).
	result := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: sha})
	if result.SHA256Hex != sha || result.SizeBytes != 2*chunkSize {
		t.Fatalf("result after retry = %+v", result)
	}

	// A digest declared at creation must match the completion digest.
	declared := patternFileSHA256(chunkSize, chunkSize)
	req2 := defaultCreateRequest()
	req2.TotalBytes = int64Ptr(chunkSize)
	req2.SHA256Hex = declared
	session2 := createSessionOK(t, e, req2)
	if _, err := writeChunkPattern(e, session2.UploadSessionID, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	other := strings.Repeat("b", 64)
	if other == declared {
		other = strings.Repeat("c", 64)
	}
	_, err = e.Complete(context.Background(), session2.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: other})
	requireCode(t, err, CodePreconditionFailed)
	completeOK(t, e, session2.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: declared})

	// Unknown session.
	_, err = e.Complete(context.Background(), newTestUUID(t), CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})
	requireCode(t, err, CodeNotFound)
}

func TestFiveGBLimitAndChunkIndexBounds(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)

	// Over 5,000,000,000 bytes is rejected at creation without writing data.
	req := defaultCreateRequest()
	req.ChunkSize = 0
	req.TotalBytes = int64Ptr(MaxUploadBytes + 1)
	_, err := e.CreateSession(context.Background(), req)
	requireCode(t, err, CodePayloadTooLarge)

	// Exactly 5,000,000,000 bytes fits in 597 chunks at the default 8 MiB.
	req = defaultCreateRequest()
	req.ChunkSize = 0
	req.TotalBytes = int64Ptr(MaxUploadBytes)
	session := createSessionOK(t, e, req)
	if session.MaxBytes != 5000000000 || session.ChunkSize != DefaultChunkSize || *session.TotalBytes != 5000000000 {
		t.Fatalf("5GB session = %+v", session)
	}
	// Completion without uploading anything fails the screen, not memory.
	_, err = e.Complete(context.Background(), session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(MaxUploadBytes), SHA256Hex: strings.Repeat("d", 64)})
	requireCode(t, err, CodePreconditionFailed)
	_, err = e.Complete(context.Background(), session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(MaxUploadBytes + 1), SHA256Hex: strings.Repeat("d", 64)})
	requireCode(t, err, CodePayloadTooLarge)

	// 5GB with a 1 MiB chunk size would need 4,769 chunks (above the 0..596 cap).
	req = defaultCreateRequest()
	req.ChunkSize = MinChunkSize
	req.TotalBytes = int64Ptr(MaxUploadBytes)
	_, err = e.CreateSession(context.Background(), req)
	requireCode(t, err, CodePayloadTooLarge)

	// 597 chunks at 1 MiB is the maximum; one more byte needs 598 chunks.
	req = defaultCreateRequest()
	req.TotalBytes = int64Ptr(MaxChunkCount * MinChunkSize)
	createSessionOK(t, e, req)
	req.TotalBytes = int64Ptr(MaxChunkCount*MinChunkSize + 1)
	_, err = e.CreateSession(context.Background(), req)
	requireCode(t, err, CodePayloadTooLarge)

	// Chunk index 596 is accepted and 597 is rejected, verified without
	// uploading the other 596 chunks.
	req = defaultCreateRequest()
	req.TotalBytes = int64Ptr(int64(MaxChunkIndex)*MinChunkSize + 10)
	sessionMax := createSessionOK(t, e, req)
	if _, err := writeChunkPattern(e, sessionMax.UploadSessionID, MaxChunkIndex, 10); err != nil {
		t.Fatalf("chunk 596: %v", err)
	}
	_, err = writeChunkPattern(e, sessionMax.UploadSessionID, MaxChunkIndex+1, 1)
	requireCode(t, err, CodePayloadTooLarge)
	progress, err := e.GetSession(context.Background(), sessionMax.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if len(progress.ReceivedChunkIndexes) != 1 || progress.ReceivedChunkIndexes[0] != 596 {
		t.Fatalf("indexes = %v, want [596]", progress.ReceivedChunkIndexes)
	}

	// Unknown total requesting an oversized total at completion is rejected
	// before any chunk-count or upload work.
	req = defaultCreateRequest()
	unknown := createSessionOK(t, e, req)
	_, err = e.Complete(context.Background(), unknown.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(MaxUploadBytes + 1), SHA256Hex: strings.Repeat("e", 64)})
	requireCode(t, err, CodePayloadTooLarge)
	// With 1 MiB chunks, 5 GB cannot be represented within 597 chunks.
	_, err = e.Complete(context.Background(), unknown.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(MaxUploadBytes), SHA256Hex: strings.Repeat("e", 64)})
	requireCode(t, err, CodePayloadTooLarge)
}

func TestUnknownTotalCannotExceedFiveGBCap(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MaxChunkSize   // 16 MiB; 299 chunks would exceed the 5 GB cap
	offset := int64(298) * chunkSize // 4,999,610,368; only 389,632 bytes remain
	remaining := MaxUploadBytes - offset
	if remaining != 389632 {
		t.Fatalf("test arithmetic: remaining = %d", remaining)
	}

	// The final chunk at index 298 is capped at the remaining 389,632 bytes.
	req := defaultCreateRequest()
	req.ChunkSize = chunkSize
	req.TotalBytes = nil
	session := createSessionOK(t, e, req)
	if _, err := writeChunkPattern(e, session.UploadSessionID, 298, remaining); err != nil {
		t.Fatalf("final capped chunk: %v", err)
	}
	// One byte more at the same index is rejected while streaming.
	req2 := defaultCreateRequest()
	req2.ChunkSize = chunkSize
	session2 := createSessionOK(t, e, req2)
	_, err := writeChunkPattern(e, session2.UploadSessionID, 298, remaining+1)
	requireCode(t, err, CodePayloadTooLarge)
	// Index 299 lies beyond the 5,000,000,000 byte limit even before data is read.
	_, err = writeChunkPattern(e, session2.UploadSessionID, 299, 1)
	requireCode(t, err, CodePayloadTooLarge)

	// With an 8 MiB chunk size, full-size 8 MiB uploads stop at the 5 GB cap:
	// index 596 is capped at 389,632 bytes and uploadedBytes never exceeds 5 GB.
	req3 := defaultCreateRequest()
	req3.ChunkSize = DefaultChunkSize
	session3 := createSessionOK(t, e, req3)
	_, err = writeChunkPattern(e, session3.UploadSessionID, 596, 389632+1)
	requireCode(t, err, CodePayloadTooLarge)
	if _, err := writeChunkPattern(e, session3.UploadSessionID, 596, 389632); err != nil {
		t.Fatalf("capped chunk at index 596: %v", err)
	}
	snap, err := e.GetSession(context.Background(), session3.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if snap.UploadedBytes != 389632 {
		t.Fatalf("uploadedBytes = %d, want 389632", snap.UploadedBytes)
	}
}

func TestCompleteResultJSONMatchesContractFields(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	req := defaultCreateRequest()
	req.Filename = "empty.txt"
	req.MimeType = "text/plain"
	session := createSessionOK(t, e, req)
	result := completeOK(t, e, session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})
	encoded, err := json.Marshal(result)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	var shape map[string]any
	if err := json.Unmarshal(encoded, &shape); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	wantKeys := []string{"attachmentId", "sizeBytes", "sha256Hex", "mimeType", "filename", "committedAt"}
	if len(shape) != len(wantKeys) {
		t.Fatalf("complete result keys = %v, want exactly %v", shape, wantKeys)
	}
	for _, key := range wantKeys {
		if _, ok := shape[key]; !ok {
			t.Fatalf("complete result missing %q: %s", key, encoded)
		}
	}
	// Internal metadata on disk keeps its storage key for host-side recovery,
	// but the file lives outside the client-facing payload.
	metaPath := filepath.Join(e.metadataDir, result.AttachmentID+".json")
	raw, err := os.ReadFile(metaPath)
	if err != nil {
		t.Fatalf("read metadata: %v", err)
	}
	if !bytes.Contains(raw, []byte(`"storageKey": "objects/`+result.AttachmentID+`"`)) {
		t.Fatalf("metadata missing internal storage key: %s", raw)
	}
	// Sanity check the content digest helper agrees with crypto/sha256.
	sum := sha256.Sum256(nil)
	if hex.EncodeToString(sum[:]) != emptyFileSHA256 {
		t.Fatal("empty digest constant mismatch")
	}
}
