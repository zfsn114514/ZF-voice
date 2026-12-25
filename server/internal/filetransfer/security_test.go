package filetransfer

import (
	"context"
	"errors"
	"os"
	"sync"
	"testing"
	"time"
)

type accessRecorder struct {
	mu    sync.Mutex
	deny  bool
	calls []AccessRequest
	byOp  map[Operation]int
}

func newAccessRecorder() *accessRecorder {
	return &accessRecorder{byOp: make(map[Operation]int)}
}

func (r *accessRecorder) authorize(_ context.Context, req AccessRequest) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.calls = append(r.calls, req)
	r.byOp[req.Operation]++
	if r.deny {
		return errors.New("permission revoked")
	}
	return nil
}

func (r *accessRecorder) setDeny(v bool) {
	r.mu.Lock()
	r.deny = v
	r.mu.Unlock()
}

func (r *accessRecorder) count(op Operation) int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.byOp[op]
}

func (r *accessRecorder) last() AccessRequest {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.calls[len(r.calls)-1]
}

func TestPermissionsRecheckedForEveryOperation(t *testing.T) {
	rec := newAccessRecorder()
	clock := newFakeClock()
	root := t.TempDir()
	e := newTestEngine(t, root, clock, func(cfg *Config) { cfg.Authorize = rec.authorize })
	ctx := context.Background()
	const chunkSize = MinChunkSize
	total := int64(2 * chunkSize)

	// Create.
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session, err := e.CreateSession(ctx, req)
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if rec.count(OpCreate) != 1 {
		t.Fatalf("OpCreate calls = %d", rec.count(OpCreate))
	}
	call := rec.last()
	if call.Operation != OpCreate || call.ServerID != testServerID || call.ChannelID != testChannelID || call.UploaderID != testUploaderID || call.ChunkIndex != -1 || call.Filename != "report.pdf" || call.MimeType != "application/pdf" || call.UploadSessionID != session.UploadSessionID {
		t.Fatalf("create access request = %+v", call)
	}

	// Every chunk write.
	if _, err := writeChunkPattern(e, session.UploadSessionID, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	call = rec.last()
	if call.Operation != OpWriteChunk || call.ChunkIndex != 0 || call.UploadSessionID != session.UploadSessionID || call.UploaderID != testUploaderID {
		t.Fatalf("chunk 0 access request = %+v", call)
	}
	if _, err := writeChunkPattern(e, session.UploadSessionID, 1, chunkSize); err != nil {
		t.Fatalf("chunk 1: %v", err)
	}
	if rec.count(OpWriteChunk) != 2 {
		t.Fatalf("OpWriteChunk calls = %d, want 2 (one per chunk)", rec.count(OpWriteChunk))
	}

	// Query.
	if _, err := e.GetSession(ctx, session.UploadSessionID); err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if rec.count(OpQuery) != 1 || rec.last().Operation != OpQuery {
		t.Fatalf("OpQuery calls = %d", rec.count(OpQuery))
	}

	// Complete.
	sha := patternFileSHA256(total, chunkSize)
	result, err := e.Complete(ctx, session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: sha})
	if err != nil {
		t.Fatalf("Complete: %v", err)
	}
	if rec.count(OpComplete) != 1 || rec.last().Operation != OpComplete {
		t.Fatalf("OpComplete calls = %d", rec.count(OpComplete))
	}

	// Download.
	dl, err := e.OpenDownload(ctx, result.AttachmentID, "")
	if err != nil {
		t.Fatalf("OpenDownload: %v", err)
	}
	call = rec.last()
	if call.Operation != OpDownload || call.AttachmentID != result.AttachmentID || call.ServerID != testServerID || call.ChannelID != testChannelID || call.UploaderID != testUploaderID || call.Filename != "report.pdf" || call.MimeType != "application/pdf" || call.ChunkIndex != -1 {
		t.Fatalf("download access request = %+v", call)
	}
	_ = dl.Close()
	if rec.count(OpDownload) != 1 {
		t.Fatalf("OpDownload calls = %d", rec.count(OpDownload))
	}

	// Abort on another session.
	sessionB := createSessionOK(t, e, defaultCreateRequest())
	if err := e.Abort(ctx, sessionB.UploadSessionID); err != nil {
		t.Fatalf("Abort: %v", err)
	}
	if rec.count(OpAbort) != 1 || rec.last().Operation != OpAbort || rec.last().UploadSessionID != sessionB.UploadSessionID {
		t.Fatalf("OpAbort calls = %d, last=%+v", rec.count(OpAbort), rec.last())
	}

	// Delete.
	if err := e.DeleteAttachment(ctx, result.AttachmentID); err != nil {
		t.Fatalf("DeleteAttachment: %v", err)
	}
	if rec.count(OpDelete) != 1 || rec.last().Operation != OpDelete || rec.last().AttachmentID != result.AttachmentID {
		t.Fatalf("OpDelete calls = %d", rec.count(OpDelete))
	}
}

func TestPermissionDeniedMapsToForbiddenAndBlocksMutation(t *testing.T) {
	rec := newAccessRecorder()
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, func(cfg *Config) { cfg.Authorize = rec.authorize })
	ctx := context.Background()
	const chunkSize = MinChunkSize

	// Prepare one committed attachment while permitted.
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(chunkSize)
	done := createSessionOK(t, e, req)
	if _, err := writeChunkPattern(e, done.UploadSessionID, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	committed := completeOK(t, e, done.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: patternFileSHA256(chunkSize, chunkSize)})

	// Prepare an active session with no chunks. text/plain allows the
	// one-byte chunk used below without a binary signature.
	pendingReq := defaultCreateRequest()
	pendingReq.Filename = "pending.txt"
	pendingReq.MimeType = "text/plain"
	pending := createSessionOK(t, e, pendingReq)
	sessionsBefore := len(e.sessions)
	uploadsBefore, err := os.ReadDir(e.uploadsDir)
	if err != nil {
		t.Fatalf("read uploads: %v", err)
	}

	rec.setDeny(true)

	_, err = e.CreateSession(ctx, defaultCreateRequest())
	requireCode(t, err, CodeForbidden)
	requireSentinel(t, err, ErrForbidden, "create denied")
	if len(e.sessions) != sessionsBefore {
		t.Fatalf("denied create changed session count: %d -> %d", sessionsBefore, len(e.sessions))
	}
	if uploadsAfter, _ := os.ReadDir(e.uploadsDir); len(uploadsAfter) != len(uploadsBefore) {
		t.Fatalf("denied create left directory entries: %v", uploadsAfter)
	}

	_, err = writeChunkPattern(e, pending.UploadSessionID, 0, 1)
	requireCode(t, err, CodeForbidden)
	_, err = e.GetSession(ctx, pending.UploadSessionID)
	requireCode(t, err, CodeForbidden)
	_, err = e.Complete(ctx, pending.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})
	requireCode(t, err, CodeForbidden)
	requireCode(t, e.Abort(ctx, pending.UploadSessionID), CodeForbidden)

	dl, err := e.OpenDownload(ctx, committed.AttachmentID, "")
	if err == nil || dl != nil {
		t.Fatalf("denied download returned client: dl=%v err=%v", dl, err)
	}
	requireCode(t, err, CodeForbidden)
	requireCode(t, e.DeleteAttachment(ctx, committed.AttachmentID), CodeForbidden)

	// Re-allowing permissions reveals no state was mutated by denied calls.
	rec.setDeny(false)
	snapshot, err := e.GetSession(ctx, pending.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession after re-allow: %v", err)
	}
	if snapshot.Status != StatusActive || snapshot.UploadedBytes != 0 || len(snapshot.ReceivedChunkIndexes) != 0 {
		t.Fatalf("denied calls mutated session: %+v", snapshot)
	}
	if _, err := writeChunkPattern(e, pending.UploadSessionID, 0, 1); err != nil {
		t.Fatalf("write after re-allow: %v", err)
	}
	if err := e.Abort(ctx, pending.UploadSessionID); err != nil {
		t.Fatalf("abort after re-allow: %v", err)
	}
	dl, err = e.OpenDownload(ctx, committed.AttachmentID, "")
	if err != nil {
		t.Fatalf("download after re-allow: %v", err)
	}
	_ = dl.Close()
}

type quotaTracker struct {
	mu         sync.Mutex
	limit      int64
	used       int64
	deny       bool
	requests   []QuotaRequest
	releases   []QuotaRelease
	releaseSum int64
}

func (q *quotaTracker) check(_ context.Context, req QuotaRequest) error {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.requests = append(q.requests, req)
	if q.deny {
		return errors.New("quota policy denied")
	}
	if req.AdditionalBytes > 0 && q.used+req.AdditionalBytes > q.limit {
		return errors.New("storage limit reached")
	}
	q.used += req.AdditionalBytes
	return nil
}

func (q *quotaTracker) release(_ context.Context, rel QuotaRelease) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.releases = append(q.releases, rel)
	q.releaseSum += rel.Bytes
	q.used -= rel.Bytes
	if q.used < 0 {
		q.used = 0
	}
}

func TestQuotaEnforcementAndRelease(t *testing.T) {
	q := &quotaTracker{limit: 2 * MinChunkSize}
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, func(cfg *Config) {
		cfg.Quota = q.check
		cfg.OnQuotaRelease = q.release
	})
	ctx := context.Background()
	const chunkSize = MinChunkSize

	// First 1 MiB reservation fits, second 2 MiB reservation exceeds the 2 MiB limit.
	s1 := createSessionOK(t, e, func() CreateRequest {
		r := defaultCreateRequest()
		r.TotalBytes = int64Ptr(chunkSize)
		return r
	}())
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(2 * chunkSize)
	_, err := e.CreateSession(ctx, req)
	requireCode(t, err, CodeQuotaExceeded)
	requireSentinel(t, err, ErrQuotaExceeded, "quota exceeded at create")
	if len(e.sessions) != 1 {
		t.Fatalf("quota-rejected create registered a session: %d", len(e.sessions))
	}
	if uploads, _ := os.ReadDir(e.uploadsDir); len(uploads) != 1 {
		t.Fatalf("quota-rejected create left files: %v", uploads)
	}
	q.mu.Lock()
	lastReq := q.requests[len(q.requests)-1]
	q.mu.Unlock()
	if lastReq.AdditionalBytes != 2*chunkSize || lastReq.TotalBytes == nil || *lastReq.TotalBytes != 2*chunkSize || lastReq.UploadSessionID == "" {
		t.Fatalf("quota request = %+v", lastReq)
	}

	// Unknown totals reserve the worst case (5,000,000,000 bytes) and are
	// rejected when the remaining quota cannot hold that reservation.
	unknownReq := defaultCreateRequest()
	unknownReq.TotalBytes = nil
	_, err = e.CreateSession(ctx, unknownReq)
	requireCode(t, err, CodeQuotaExceeded)
	q.mu.Lock()
	lastReq = q.requests[len(q.requests)-1]
	q.mu.Unlock()
	if lastReq.AdditionalBytes != MaxUploadBytes || lastReq.TotalBytes != nil {
		t.Fatalf("unknown-total quota request = %+v", lastReq)
	}

	// Aborting releases the reservation, allowing a larger session afterwards.
	if err := e.Abort(ctx, s1.UploadSessionID); err != nil {
		t.Fatalf("Abort: %v", err)
	}
	q.mu.Lock()
	if len(q.releases) != 1 || q.releases[0].Reason != ReleaseReasonAborted || q.releases[0].Bytes != chunkSize || q.releases[0].UploadSessionID != s1.UploadSessionID {
		t.Fatalf("abort releases = %+v", q.releases)
	}
	if q.used != 0 {
		t.Fatalf("used after abort = %d", q.used)
	}
	q.mu.Unlock()

	s2 := createSessionOK(t, e, req)
	uploadAllChunks(t, e, s2.UploadSessionID, 2*chunkSize, chunkSize)
	sha := patternFileSHA256(2*chunkSize, chunkSize)

	// Completion re-checks quota (AdditionalBytes=0); a denial leaves the
	// session active with its chunks intact.
	q.mu.Lock()
	q.deny = true
	q.mu.Unlock()
	_, err = e.Complete(ctx, s2.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: sha})
	requireCode(t, err, CodeQuotaExceeded)
	q.mu.Lock()
	lastReq = q.requests[len(q.requests)-1]
	q.mu.Unlock()
	if lastReq.AdditionalBytes != 0 || lastReq.TotalBytes == nil || *lastReq.TotalBytes != 2*chunkSize || lastReq.UploadSessionID != s2.UploadSessionID {
		t.Fatalf("completion quota request = %+v", lastReq)
	}
	snap, err := e.GetSession(ctx, s2.UploadSessionID)
	if err != nil || snap.Status != StatusActive || len(snap.ReceivedChunkIndexes) != 2 {
		t.Fatalf("session after quota-denied completion = %+v, err=%v", snap, err)
	}
	q.mu.Lock()
	q.deny = false
	q.mu.Unlock()
	result := completeOK(t, e, s2.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(2 * chunkSize), SHA256Hex: sha})

	// Deleting the attachment releases its committed bytes.
	if err := e.DeleteAttachment(ctx, result.AttachmentID); err != nil {
		t.Fatalf("DeleteAttachment: %v", err)
	}
	q.mu.Lock()
	lastRel := q.releases[len(q.releases)-1]
	usedAfterDelete := q.used
	q.mu.Unlock()
	if lastRel.Reason != ReleaseReasonDeleted || lastRel.Bytes != 2*chunkSize || lastRel.AttachmentID != result.AttachmentID || usedAfterDelete != 0 {
		t.Fatalf("delete release = %+v, used=%d", lastRel, usedAfterDelete)
	}

	// Expiry cleanup releases the reservation of an abandoned session.
	s3 := createSessionOK(t, e, func() CreateRequest {
		r := defaultCreateRequest()
		r.TotalBytes = int64Ptr(chunkSize)
		r.TTL = time.Hour
		return r
	}())
	clock.Advance(time.Hour)
	count, err := e.CleanupExpired(ctx)
	if err != nil || count != 1 {
		t.Fatalf("CleanupExpired = (%d, %v), want (1, nil)", count, err)
	}
	q.mu.Lock()
	lastRel = q.releases[len(q.releases)-1]
	usedAfterExpiry := q.used
	q.mu.Unlock()
	if lastRel.Reason != ReleaseReasonExpired || lastRel.Bytes != chunkSize || lastRel.UploadSessionID != s3.UploadSessionID || usedAfterExpiry != 0 {
		t.Fatalf("expiry release = %+v, used=%d", lastRel, usedAfterExpiry)
	}
}

func TestQuotaUnknownTotalReservationAdjustedAtCompletion(t *testing.T) {
	q := &quotaTracker{limit: MaxUploadBytes}
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, func(cfg *Config) {
		cfg.Quota = q.check
		cfg.OnQuotaRelease = q.release
	})
	ctx := context.Background()
	const chunkSize = MinChunkSize

	// Unknown total reserves the worst case (MaxUploadBytes).
	session := createSessionOK(t, e, defaultCreateRequest())
	q.mu.Lock()
	if q.used != MaxUploadBytes {
		t.Fatalf("used after unknown-total create = %d, want %d", q.used, MaxUploadBytes)
	}
	q.mu.Unlock()

	writeChunkPattern(e, session.UploadSessionID, 0, chunkSize)
	sha := patternChunkSHA256(0, chunkSize)
	result := completeOK(t, e, session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: sha})

	q.mu.Lock()
	usedAfterComplete := q.used
	var adjust *QuotaRelease
	for i := range q.releases {
		if q.releases[i].Reason == ReleaseReasonCompleted {
			rel := q.releases[i]
			adjust = &rel
		}
	}
	q.mu.Unlock()
	if adjust == nil {
		t.Fatalf("no completed reservation adjustment release recorded: %+v", q.releases)
	}
	if adjust.Bytes != MaxUploadBytes-chunkSize || adjust.UploadSessionID != session.UploadSessionID || adjust.AttachmentID != result.AttachmentID {
		t.Fatalf("completed adjustment release = %+v", adjust)
	}
	if usedAfterComplete != chunkSize {
		t.Fatalf("used after completion = %d, want committed size %d", usedAfterComplete, chunkSize)
	}

	if err := e.DeleteAttachment(ctx, result.AttachmentID); err != nil {
		t.Fatalf("DeleteAttachment: %v", err)
	}
	q.mu.Lock()
	usedAfterDelete := q.used
	lastRel := q.releases[len(q.releases)-1]
	q.mu.Unlock()
	if lastRel.Reason != ReleaseReasonDeleted || lastRel.Bytes != chunkSize || usedAfterDelete != 0 {
		t.Fatalf("after delete: release=%+v used=%d", lastRel, usedAfterDelete)
	}
}

func TestAbortLifecycleAndIdempotency(t *testing.T) {
	q := &quotaTracker{limit: MaxUploadBytes * 2}
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, func(cfg *Config) {
		cfg.Quota = q.check
		cfg.OnQuotaRelease = q.release
	})
	ctx := context.Background()
	const chunkSize = MinChunkSize
	total := int64(2 * chunkSize)

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)
	if _, err := writeChunkPattern(e, session.UploadSessionID, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	if err := e.Abort(ctx, session.UploadSessionID); err != nil {
		t.Fatalf("Abort: %v", err)
	}
	snap, err := e.GetSession(ctx, session.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession after abort: %v", err)
	}
	if snap.Status != StatusAborted || snap.UploadedBytes != 0 || len(snap.ReceivedChunkIndexes) != 0 {
		t.Fatalf("aborted snapshot = %+v", snap)
	}
	if _, err := os.Stat(e.chunksDir(session.UploadSessionID)); !os.IsNotExist(err) {
		t.Fatalf("chunks dir survived abort: %v", err)
	}
	// Idempotent second abort does not release quota again.
	if err := e.Abort(ctx, session.UploadSessionID); err != nil {
		t.Fatalf("second Abort: %v", err)
	}
	q.mu.Lock()
	if len(q.releases) != 1 || q.releases[0].Reason != ReleaseReasonAborted || q.releases[0].Bytes != total {
		t.Fatalf("abort releases = %+v", q.releases)
	}
	q.mu.Unlock()
	// Writes and completion after abort conflict.
	_, err = writeChunkPattern(e, session.UploadSessionID, 1, chunkSize)
	requireCode(t, err, CodeConflict)
	_, err = e.Complete(ctx, session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: patternFileSHA256(total, chunkSize)})
	requireCode(t, err, CodeConflict)

	// Aborting an unknown-total session releases the maximum reservation.
	unknown := createSessionOK(t, e, defaultCreateRequest())
	if err := e.Abort(ctx, unknown.UploadSessionID); err != nil {
		t.Fatalf("Abort unknown-total: %v", err)
	}
	q.mu.Lock()
	lastRel := q.releases[len(q.releases)-1]
	q.mu.Unlock()
	if lastRel.Bytes != MaxUploadBytes || lastRel.Reason != ReleaseReasonAborted {
		t.Fatalf("unknown-total abort release = %+v", lastRel)
	}
}

func TestExpiryTransitionsAndCleanupScan(t *testing.T) {
	q := &quotaTracker{limit: MaxUploadBytes * 4}
	clock := newFakeClock()
	root := t.TempDir()
	e := newTestEngine(t, root, clock, func(cfg *Config) {
		cfg.Quota = q.check
		cfg.OnQuotaRelease = q.release
	})
	ctx := context.Background()
	const chunkSize = MinChunkSize

	reqA := defaultCreateRequest()
	reqA.TotalBytes = int64Ptr(chunkSize)
	reqA.TTL = time.Hour
	sessionA := createSessionOK(t, e, reqA)
	if _, err := writeChunkPattern(e, sessionA.UploadSessionID, 0, chunkSize); err != nil {
		t.Fatalf("chunk 0: %v", err)
	}
	reqB := defaultCreateRequest()
	reqB.TotalBytes = int64Ptr(chunkSize)
	reqB.TTL = time.Hour
	sessionB := createSessionOK(t, e, reqB)

	// A completed session stays completed even after its expiry time.
	reqD := defaultCreateRequest()
	reqD.Filename = "empty.txt"
	reqD.MimeType = "text/plain"
	reqD.TotalBytes = int64Ptr(0)
	reqD.TTL = time.Hour
	sessionD := createSessionOK(t, e, reqD)
	done := completeOK(t, e, sessionD.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})

	clock.Advance(30 * time.Minute)
	if count, err := e.CleanupExpired(ctx); err != nil || count != 0 {
		t.Fatalf("early CleanupExpired = (%d, %v), want (0, nil)", count, err)
	}
	if snap, err := e.GetSession(ctx, sessionA.UploadSessionID); err != nil || snap.Status != StatusActive {
		t.Fatalf("session A before expiry = %+v, err=%v", snap, err)
	}

	clock.Advance(30 * time.Minute) // exactly at expiresAt
	_, err := e.GetSession(ctx, sessionA.UploadSessionID)
	requireCode(t, err, CodeExpired)
	requireSentinel(t, err, ErrExpired, "expired query")
	// Repeated access stays expired and does not release quota twice.
	_, err = e.GetSession(ctx, sessionA.UploadSessionID)
	requireCode(t, err, CodeExpired)
	_, err = writeChunkPattern(e, sessionA.UploadSessionID, 1, 1)
	requireCode(t, err, CodeExpired)
	_, err = e.Complete(ctx, sessionA.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(chunkSize), SHA256Hex: patternChunkSHA256(0, chunkSize)})
	requireCode(t, err, CodeExpired)
	requireCode(t, e.Abort(ctx, sessionA.UploadSessionID), CodeExpired)

	if _, err := os.Stat(e.chunksDir(sessionA.UploadSessionID)); !os.IsNotExist(err) {
		t.Fatalf("expired session kept temporary chunks: %v", err)
	}
	q.mu.Lock()
	if len(q.releases) != 1 || q.releases[0].Reason != ReleaseReasonExpired || q.releases[0].Bytes != chunkSize || q.releases[0].UploadSessionID != sessionA.UploadSessionID {
		t.Fatalf("expiry releases = %+v", q.releases)
	}
	q.mu.Unlock()

	// The cleanup scan transitions the remaining overdue active session once.
	count, err := e.CleanupExpired(ctx)
	if err != nil || count != 1 {
		t.Fatalf("CleanupExpired = (%d, %v), want (1, nil)", count, err)
	}
	if count, err = e.CleanupExpired(ctx); err != nil || count != 0 {
		t.Fatalf("second CleanupExpired = (%d, %v), want (0, nil)", count, err)
	}
	_, err = e.GetSession(ctx, sessionB.UploadSessionID)
	requireCode(t, err, CodeExpired)
	q.mu.Lock()
	lastRel := q.releases[len(q.releases)-1]
	q.mu.Unlock()
	if lastRel.Reason != ReleaseReasonExpired || lastRel.UploadSessionID != sessionB.UploadSessionID || lastRel.Bytes != chunkSize {
		t.Fatalf("cleanup release = %+v", lastRel)
	}

	// Completed sessions never transition to expired.
	if _, err := e.GetSession(ctx, sessionD.UploadSessionID); err != nil {
		t.Fatalf("completed session after expiry time: %v", err)
	}
	dl, err := e.OpenDownload(ctx, done.AttachmentID, "")
	if err != nil {
		t.Fatalf("download completed attachment after session TTL: %v", err)
	}
	_ = dl.Close()
	clock.Advance(5 * time.Hour)
	if count, err := e.CleanupExpired(ctx); err != nil || count != 0 {
		t.Fatalf("CleanupExpired after completed sessions = (%d, %v)", count, err)
	}

	// Persisted expired state is visible on reopen and stays expired.
	e2 := newTestEngine(t, root, clock, func(cfg *Config) {
		cfg.Quota = q.check
		cfg.OnQuotaRelease = q.release
	})
	_, err = e2.GetSession(ctx, sessionB.UploadSessionID)
	requireCode(t, err, CodeExpired)
	_, err = e2.GetSession(ctx, sessionA.UploadSessionID)
	requireCode(t, err, CodeExpired)
	completed, err := e2.GetSession(ctx, sessionD.UploadSessionID)
	if err != nil || completed.Status != StatusCompleted {
		t.Fatalf("reopened completed session = %+v, err=%v", completed, err)
	}
}
