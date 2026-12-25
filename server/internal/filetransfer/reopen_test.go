package filetransfer

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"os"
	"testing"
)

func TestReopenStoreResumesInterruptedUpload(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	ctx := context.Background()
	const chunkSize = MinChunkSize

	e1 := newTestEngine(t, root, clock, nil)
	req := defaultCreateRequest()
	req.TotalBytes = nil
	session := createSessionOK(t, e1, req)
	id := session.UploadSessionID
	finalSize := int64(9)
	total := int64(2*chunkSize) + finalSize

	// Out-of-order partial upload before the simulated restart.
	if _, err := writeChunkPattern(e1, id, 2, finalSize); err != nil {
		t.Fatalf("chunk 2: %v", err)
	}
	if _, err := writeChunkPattern(e1, id, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}

	// Reopen the same root with a brand new engine instance.
	e2 := newTestEngine(t, root, clock, nil)
	snap, err := e2.GetSession(ctx, id)
	if err != nil {
		t.Fatalf("GetSession after reopen: %v", err)
	}
	if snap.Status != StatusActive || snap.UploadedBytes != chunkSize+finalSize {
		t.Fatalf("reopened snapshot = %+v", snap)
	}
	if len(snap.ReceivedChunkIndexes) != 2 || snap.ReceivedChunkIndexes[0] != 0 || snap.ReceivedChunkIndexes[1] != 2 {
		t.Fatalf("reopened indexes = %v, want [0 2]", snap.ReceivedChunkIndexes)
	}
	if snap.TotalBytes != nil {
		t.Fatalf("reopened totalBytes = %d, want nil (unknown at creation)", *snap.TotalBytes)
	}
	if snap.ChunkSize != chunkSize || snap.ServerID != testServerID || snap.ChannelID != testChannelID || snap.UploaderID != testUploaderID || snap.ExpiresAt != "2026-12-26T10:00:00.000Z" {
		t.Fatalf("reopened session fields = %+v", snap)
	}

	// Already-received chunks remain idempotent after reopen; the missing
	// chunk is accepted and the upload completes.
	dup, err := writeChunkPattern(e2, id, 0, chunkSize)
	if err != nil || dup.UploadedBytes != chunkSize+finalSize {
		t.Fatalf("duplicate after reopen = %+v, err=%v", dup, err)
	}
	if _, err := writeChunkPattern(e2, id, 1, chunkSize); err != nil {
		t.Fatalf("missing chunk 1 after reopen: %v", err)
	}
	expectedSHA := patternFileSHA256(total, chunkSize)
	result := completeOK(t, e2, id, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: expectedSHA})
	if result.SizeBytes != total || result.SHA256Hex != expectedSHA {
		t.Fatalf("complete after reopen = %+v", result)
	}

	// Reopen again after completion: session, idempotent completion and the
	// committed attachment all survive.
	e3 := newTestEngine(t, root, clock, nil)
	done, err := e3.GetSession(ctx, id)
	if err != nil || done.Status != StatusCompleted || done.UploadedBytes != total || len(done.ReceivedChunkIndexes) != 3 {
		t.Fatalf("completed session after reopen = %+v, err=%v", done, err)
	}
	retry := completeOK(t, e3, id, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: expectedSHA})
	if retry != result {
		t.Fatalf("idempotent complete after reopen = %+v, want %+v", retry, result)
	}
	dl, err := e3.OpenDownload(ctx, result.AttachmentID, "")
	if err != nil {
		t.Fatalf("download after reopen: %v", err)
	}
	h := sha256.New()
	if _, err := io.Copy(h, dl.Body); err != nil {
		t.Fatalf("read download: %v", err)
	}
	_ = dl.Close()
	if got := hex.EncodeToString(h.Sum(nil)); got != expectedSHA {
		t.Fatalf("reopened download sha = %s, want %s", got, expectedSHA)
	}
	if dl.Attachment.Filename != "report.pdf" || dl.ContentType != "application/pdf" || dl.ContentLength != total {
		t.Fatalf("reopened download metadata = %+v", dl.Attachment)
	}
}

func TestReopenStoreKeepsAbortedStatus(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	ctx := context.Background()
	e1 := newTestEngine(t, root, clock, nil)
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(MinChunkSize)
	session := createSessionOK(t, e1, req)
	if _, err := writeChunkPattern(e1, session.UploadSessionID, 0, MinChunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	if err := e1.Abort(ctx, session.UploadSessionID); err != nil {
		t.Fatalf("Abort: %v", err)
	}

	e2 := newTestEngine(t, root, clock, nil)
	snap, err := e2.GetSession(ctx, session.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession after reopen: %v", err)
	}
	if snap.Status != StatusAborted || snap.UploadedBytes != 0 || len(snap.ReceivedChunkIndexes) != 0 {
		t.Fatalf("reopened aborted snapshot = %+v", snap)
	}
	if err := e2.Abort(ctx, session.UploadSessionID); err != nil {
		t.Fatalf("idempotent abort after reopen: %v", err)
	}
	_, err = writeChunkPattern(e2, session.UploadSessionID, 0, MinChunkSize)
	requireCode(t, err, CodeConflict)
}

func TestReopenRejectsCorruptState(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e1 := newTestEngine(t, root, clock, nil)
	session := createSessionOK(t, e1, defaultCreateRequest())

	if err := os.WriteFile(e1.sessionFile(session.UploadSessionID), []byte("{not-json"), 0o600); err != nil {
		t.Fatalf("corrupt session file: %v", err)
	}
	cfg := Config{RootDir: root, Clock: clock.Now}
	if _, err := NewEngine(cfg); err == nil {
		t.Fatal("NewEngine succeeded with a corrupt session.json")
	}

	// Corrupt attachment metadata is rejected as well.
	e2root := t.TempDir()
	e2 := newTestEngine(t, e2root, clock, nil)
	req := defaultCreateRequest()
	req.Filename = "empty.txt"
	req.MimeType = "text/plain"
	s2 := createSessionOK(t, e2, req)
	result := completeOK(t, e2, s2.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})
	if err := os.WriteFile(e2.metadataPath(result.AttachmentID), []byte("garbage"), 0o600); err != nil {
		t.Fatalf("corrupt metadata: %v", err)
	}
	if _, err := NewEngine(Config{RootDir: e2root, Clock: clock.Now}); err == nil {
		t.Fatal("NewEngine succeeded with corrupt attachment metadata")
	}
}
