package filetransfer

import (
	"context"
	"os"
	"strings"
	"testing"
)

func TestWriteChunkSourceFailureLeavesNoState(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(chunkSize)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID

	// Simulate a dropped connection / source read error midway through a chunk.
	reader := newFailingPatternReader(0, chunkSize, 3*copyBufSize+17)
	_, err := e.WriteChunk(context.Background(), id, 0, patternChunkSHA256(0, chunkSize), reader)
	requireCode(t, err, CodeInternalError)

	assertSessionUntouched(t, e, id)
	if entries, _ := os.ReadDir(e.chunksDir(id)); len(entries) != 0 {
		t.Fatalf("partial chunk files left after source failure: %v", entries)
	}
	// The chunk can be retried cleanly.
	if _, err := writeChunkPattern(e, id, 0, chunkSize); err != nil {
		t.Fatalf("retry after source failure: %v", err)
	}
	completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: patternFileSHA256(chunkSize, chunkSize)})
}

func assertSessionUntouched(t *testing.T, e *Engine, id string) {
	t.Helper()
	snap, err := e.GetSession(context.Background(), id)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if snap.UploadedBytes != 0 || len(snap.ReceivedChunkIndexes) != 0 || snap.Status != StatusActive {
		t.Fatalf("session mutated by failed operation: %+v", snap)
	}
}

// TestWriteChunkDiskFailures simulates disk-level write failures using real
// filesystem obstructions (directories where the engine expects files), so no
// production test hooks are required.
func TestWriteChunkDiskFailures(t *testing.T) {
	const chunkSize = MinChunkSize
	ctx := context.Background()

	t.Run("cannot create temporary part file", func(t *testing.T) {
		clock := newFakeClock()
		e := newTestEngine(t, "", clock, nil)
		req := defaultCreateRequest()
		req.TotalBytes = int64Ptr(chunkSize)
		session := createSessionOK(t, e, req)
		id := session.UploadSessionID

		blocker := e.chunkPartPath(id, 0)
		if err := os.MkdirAll(blocker, 0o700); err != nil {
			t.Fatalf("prepare blocker: %v", err)
		}
		_, err := writeChunkPattern(e, id, 0, chunkSize)
		requireCode(t, err, CodeInternalError)
		assertSessionUntouched(t, e, id)

		if err := os.Remove(blocker); err != nil {
			t.Fatalf("remove blocker: %v", err)
		}
		if _, err := writeChunkPattern(e, id, 0, chunkSize); err != nil {
			t.Fatalf("retry after disk recovered: %v", err)
		}
	})

	t.Run("cannot finalize chunk file", func(t *testing.T) {
		clock := newFakeClock()
		e := newTestEngine(t, "", clock, nil)
		req := defaultCreateRequest()
		req.TotalBytes = int64Ptr(chunkSize)
		session := createSessionOK(t, e, req)
		id := session.UploadSessionID

		blocker := e.chunkPath(id, 0)
		if err := os.MkdirAll(blocker, 0o700); err != nil {
			t.Fatalf("prepare blocker: %v", err)
		}
		_, err := writeChunkPattern(e, id, 0, chunkSize)
		requireCode(t, err, CodeInternalError)
		assertSessionUntouched(t, e, id)
		if _, statErr := os.Stat(e.chunkPartPath(id, 0)); !os.IsNotExist(statErr) {
			t.Fatalf("part file left after failed rename: %v", statErr)
		}

		if err := os.Remove(blocker); err != nil {
			t.Fatalf("remove blocker: %v", err)
		}
		if _, err := writeChunkPattern(e, id, 0, chunkSize); err != nil {
			t.Fatalf("retry after rename recovered: %v", err)
		}
	})

	t.Run("cannot persist session metadata rolls back chunk", func(t *testing.T) {
		clock := newFakeClock()
		e := newTestEngine(t, "", clock, nil)
		req := defaultCreateRequest()
		req.TotalBytes = int64Ptr(chunkSize)
		session := createSessionOK(t, e, req)
		id := session.UploadSessionID

		blocker := e.sessionFile(id) + ".tmp"
		if err := os.MkdirAll(blocker, 0o700); err != nil {
			t.Fatalf("prepare blocker: %v", err)
		}
		_, err := writeChunkPattern(e, id, 0, chunkSize)
		requireCode(t, err, CodeInternalError)
		assertSessionUntouched(t, e, id)
		if _, statErr := os.Stat(e.chunkPath(id, 0)); !os.IsNotExist(statErr) {
			t.Fatalf("finalized chunk file left after persist failure: %v", statErr)
		}
		if _, statErr := os.Stat(e.chunkPartPath(id, 0)); !os.IsNotExist(statErr) {
			t.Fatalf("part file left after persist failure: %v", statErr)
		}
		// On-disk session.json must still be valid and unchanged.
		raw, readErr := os.ReadFile(e.sessionFile(id))
		if readErr != nil || !strings.Contains(string(raw), `"uploadedBytes": 0`) {
			t.Fatalf("session.json corrupted after persist failure: %v %s", readErr, raw)
		}

		if err := os.Remove(blocker); err != nil {
			t.Fatalf("remove blocker: %v", err)
		}
		if _, err := writeChunkPattern(e, id, 0, chunkSize); err != nil {
			t.Fatalf("retry after metadata write recovered: %v", err)
		}
		if err := e.Abort(ctx, id); err != nil {
			t.Fatalf("Abort: %v", err)
		}
	})
}

func TestCompleteDiskFailuresRollBackAtomically(t *testing.T) {
	const chunkSize = MinChunkSize
	ctx := context.Background()
	sha := patternFileSHA256(chunkSize, chunkSize)

	prepare := func(t *testing.T) (*Engine, string) {
		t.Helper()
		clock := newFakeClock()
		e := newTestEngine(t, "", clock, nil)
		req := defaultCreateRequest()
		req.TotalBytes = int64Ptr(chunkSize)
		session := createSessionOK(t, e, req)
		if _, err := writeChunkPattern(e, session.UploadSessionID, 0, chunkSize); err != nil {
			t.Fatalf("chunk 0: %v", err)
		}
		return e, session.UploadSessionID
	}

	requireActiveWithChunks := func(t *testing.T, e *Engine, id string) {
		t.Helper()
		snap, err := e.GetSession(ctx, id)
		if err != nil {
			t.Fatalf("GetSession: %v", err)
		}
		if snap.Status != StatusActive || snap.UploadedBytes != chunkSize || len(snap.ReceivedChunkIndexes) != 1 || snap.ReceivedChunkIndexes[0] != 0 {
			t.Fatalf("session not intact after failure: %+v", snap)
		}
		if _, err := os.Stat(e.chunkPath(id, 0)); err != nil {
			t.Fatalf("chunk file missing after failure: %v", err)
		}
		if entries, _ := os.ReadDir(e.objectsDir); len(entries) != 0 {
			t.Fatalf("object store has files after failed completion: %v", entries)
		}
		if entries, _ := os.ReadDir(e.metadataDir); len(entries) != 0 {
			t.Fatalf("metadata store has files after failed completion: %v", entries)
		}
		if len(e.attachments) != 0 {
			t.Fatalf("failed completion registered %d attachments", len(e.attachments))
		}
	}

	t.Run("staging file cannot be created", func(t *testing.T) {
		e, id := prepare(t)
		blocker := e.stagingPath(id)
		if err := os.MkdirAll(blocker, 0o700); err != nil {
			t.Fatalf("prepare blocker: %v", err)
		}
		_, err := e.Complete(ctx, id, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: sha})
		requireCode(t, err, CodeInternalError)
		requireActiveWithChunks(t, e, id)
		if err := os.Remove(blocker); err != nil {
			t.Fatalf("remove blocker: %v", err)
		}
		result := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: sha})
		if result.SHA256Hex != sha {
			t.Fatalf("retry result = %+v", result)
		}
	})

	t.Run("attachment metadata cannot be persisted", func(t *testing.T) {
		e, id := prepare(t)
		if err := os.RemoveAll(e.metadataDir); err != nil {
			t.Fatalf("remove metadata dir: %v", err)
		}
		if err := os.WriteFile(e.metadataDir, []byte("blocked"), 0o600); err != nil {
			t.Fatalf("create metadata blocker file: %v", err)
		}
		_, err := e.Complete(ctx, id, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: sha})
		requireCode(t, err, CodeInternalError)
		requireActiveWithChunks(t, e, id)
		if err := os.Remove(e.metadataDir); err != nil {
			t.Fatalf("remove blocker: %v", err)
		}
		if err := os.MkdirAll(e.metadataDir, 0o700); err != nil {
			t.Fatalf("restore metadata dir: %v", err)
		}
		completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: sha})
	})

	t.Run("session metadata cannot be persisted after object commit", func(t *testing.T) {
		e, id := prepare(t)
		blocker := e.sessionFile(id) + ".tmp"
		if err := os.MkdirAll(blocker, 0o700); err != nil {
			t.Fatalf("prepare blocker: %v", err)
		}
		_, err := e.Complete(ctx, id, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: sha})
		requireCode(t, err, CodeInternalError)
		requireActiveWithChunks(t, e, id)
		if _, statErr := os.Stat(e.stagingPath(id)); !os.IsNotExist(statErr) {
			t.Fatalf("staging file left after rollback: %v", statErr)
		}
		if err := os.Remove(blocker); err != nil {
			t.Fatalf("remove blocker: %v", err)
		}
		result := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: sha})
		if result.SHA256Hex != sha {
			t.Fatalf("retry result = %+v", result)
		}
	})
}
