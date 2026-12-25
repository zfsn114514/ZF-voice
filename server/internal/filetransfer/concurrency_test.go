package filetransfer

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"strings"
	"sync"
	"testing"
)

func TestConcurrentChunksSameSession(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	const chunkCount = 8
	total := int64(chunkCount) * chunkSize
	ctx := context.Background()

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID

	errs := make(chan error, chunkCount)
	var wg sync.WaitGroup
	for i := 0; i < chunkCount; i++ {
		// Co-prime stride yields out-of-order concurrent writes.
		index := (i * 3) % chunkCount
		wg.Add(1)
		go func(index int) {
			defer wg.Done()
			_, err := writeChunkPattern(e, id, index, chunkSize)
			if err != nil {
				errs <- err
			}
		}(index)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent chunk write failed: %v", err)
	}

	snap, err := e.GetSession(ctx, id)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if snap.UploadedBytes != total || len(snap.ReceivedChunkIndexes) != chunkCount {
		t.Fatalf("snapshot after concurrent writes = %+v", snap)
	}
	for i, idx := range snap.ReceivedChunkIndexes {
		if idx != i {
			t.Fatalf("receivedChunkIndexes = %v", snap.ReceivedChunkIndexes)
		}
	}
	// Temporary directory contains exactly the finalized chunks, no part files.
	entries, err := os.ReadDir(e.chunksDir(id))
	if err != nil {
		t.Fatalf("read chunks dir: %v", err)
	}
	if len(entries) != chunkCount {
		t.Fatalf("chunk dir has %d entries, want %d", len(entries), chunkCount)
	}
	for _, entry := range entries {
		if !strings.HasSuffix(entry.Name(), ".chunk") {
			t.Fatalf("unexpected temporary file %q", entry.Name())
		}
	}
	raw, err := os.ReadFile(e.sessionFile(id))
	if err != nil {
		t.Fatalf("read session.json: %v", err)
	}
	var state sessionState
	if err := json.Unmarshal(raw, &state); err != nil {
		t.Fatalf("session.json is not valid JSON after concurrency: %v", err)
	}
	if state.UploadedBytes != total || len(state.Chunks) != chunkCount {
		t.Fatalf("persisted state = %+v", state)
	}

	expectedSHA := patternFileSHA256(total, chunkSize)
	result := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: expectedSHA})
	if result.SHA256Hex != expectedSHA || result.SizeBytes != total {
		t.Fatalf("result = %+v", result)
	}
}

func TestConcurrentSessionsAndDuplicates(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	ctx := context.Background()

	// Multiple sessions upload in parallel.
	const sessions = 3
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(2 * chunkSize)
	ids := make([]string, sessions)
	for i := range ids {
		ids[i] = createSessionOK(t, e, req).UploadSessionID
	}
	errs := make(chan error, sessions*2)
	var wg sync.WaitGroup
	for _, id := range ids {
		for index := 0; index < 2; index++ {
			wg.Add(1)
			go func(id string, index int) {
				defer wg.Done()
				if _, err := writeChunkPattern(e, id, index, chunkSize); err != nil {
					errs <- err
				}
			}(id, index)
		}
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent session write failed: %v", err)
	}
	attachmentIDs := make(map[string]bool)
	expectedSHA := patternFileSHA256(2*chunkSize, chunkSize)
	for _, id := range ids {
		snap, err := e.GetSession(ctx, id)
		if err != nil || snap.UploadedBytes != 2*chunkSize || len(snap.ReceivedChunkIndexes) != 2 {
			t.Fatalf("session %s snapshot = %+v, err=%v", id, snap, err)
		}
		res := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: expectedSHA})
		if res.SizeBytes != 2*chunkSize || attachmentIDs[res.AttachmentID] {
			t.Fatalf("unexpected result for session %s: %+v", id, res)
		}
		attachmentIDs[res.AttachmentID] = true
	}

	// Concurrent duplicate writes of the same chunk with the same digest all
	// succeed and count the chunk once.
	dupReq := defaultCreateRequest()
	dupReq.TotalBytes = int64Ptr(chunkSize)
	dupID := createSessionOK(t, e, dupReq).UploadSessionID
	const duplicates = 4
	errs = make(chan error, duplicates)
	wg = sync.WaitGroup{}
	for i := 0; i < duplicates; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if _, err := writeChunkPattern(e, dupID, 0, chunkSize); err != nil {
				errs <- err
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent duplicate write failed: %v", err)
	}
	snap, err := e.GetSession(ctx, dupID)
	if err != nil || snap.UploadedBytes != chunkSize || len(snap.ReceivedChunkIndexes) != 1 {
		t.Fatalf("duplicate session snapshot = %+v, err=%v", snap, err)
	}

	// Concurrent writes to the same index with different content: exactly one
	// wins, the other is a conflict, and state reflects the winner only.
	conflictReq := defaultCreateRequest()
	conflictReq.TotalBytes = int64Ptr(chunkSize)
	conflictID := createSessionOK(t, e, conflictReq).UploadSessionID
	contentA := patternBytesWithPDFSignature(0, chunkSize)
	contentB := patternBytesWithPDFSignature(5, chunkSize)
	hashA := sha256HexOfBytes(contentA)
	hashB := sha256HexOfBytes(contentB)
	if hashA == hashB {
		t.Fatal("test setup error: distinct patterns produced identical hashes")
	}
	results := make(chan error, 2)
	wg = sync.WaitGroup{}
	for _, spec := range []struct {
		content []byte
		hash    string
	}{{contentA, hashA}, {contentB, hashB}} {
		wg.Add(1)
		go func(content []byte, hash string) {
			defer wg.Done()
			_, err := e.WriteChunk(ctx, conflictID, 0, hash, bytes.NewReader(content))
			results <- err
		}(spec.content, spec.hash)
	}
	wg.Wait()
	close(results)
	succeeded, conflicted := 0, 0
	for err := range results {
		switch {
		case err == nil:
			succeeded++
		case CodeOf(err) == CodeConflict:
			conflicted++
		default:
			t.Fatalf("unexpected concurrent conflict error: %v", err)
		}
	}
	if succeeded != 1 || conflicted != 1 {
		t.Fatalf("concurrent conflicting writes: %d succeeded, %d conflicted; want 1 and 1", succeeded, conflicted)
	}
	h := e.sessionHandleFor(conflictID)
	h.mu.Lock()
	gotHash := h.state.Chunks[0].SHA256Hex
	gotUploaded := h.state.UploadedBytes
	h.mu.Unlock()
	if gotUploaded != chunkSize || (gotHash != hashA && gotHash != hashB) {
		t.Fatalf("state after conflict = hash %s uploaded %d", gotHash, gotUploaded)
	}
	completeOK(t, e, conflictID, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: gotHash})
}
