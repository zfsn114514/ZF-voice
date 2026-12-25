package filetransfer

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"sync"
	"testing"
)

const reconcileSmallTotal = int64(10)

type quotaRecorder struct {
	mu       sync.Mutex
	releases []QuotaRelease
}

func (r *quotaRecorder) record(_ context.Context, rel QuotaRelease) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.releases = append(r.releases, rel)
}

func (r *quotaRecorder) snapshot() []QuotaRelease {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make([]QuotaRelease, len(r.releases))
	copy(out, r.releases)
	return out
}

// completeSmallPatternSession creates, fills and commits a small PDF-prefixed
// attachment, returning the session id and commit result.
func completeSmallPatternSession(t *testing.T, e *Engine, total int64) (string, UploadCompleteResult) {
	t.Helper()
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)
	sha := uploadAllChunks(t, e, session.UploadSessionID, total, req.ChunkSize)
	result := completeOK(t, e, session.UploadSessionID, CompleteRequest{
		TotalBytes: int64Ptr(total),
		SHA256Hex:  sha,
	})
	return session.UploadSessionID, result
}

func mustWriteFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatalf("mkdir %s: %v", filepath.Dir(path), err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func mustNotExist(t *testing.T, path, label string) {
	t.Helper()
	if _, err := os.Stat(path); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("%s still exists at %s (stat err=%v)", label, path, err)
	}
}

func testSmallFileSHA(chunkSize int64) string {
	return patternFileSHA256(reconcileSmallTotal, chunkSize)
}

func TestReconcileRemovesStrayUploadDirsAndTempFiles(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e := newTestEngine(t, root, clock, nil)
	ctx := context.Background()

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(reconcileSmallTotal)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID
	if _, err := writeChunkPattern(e, id, 0, reconcileSmallTotal); err != nil {
		t.Fatalf("write chunk: %v", err)
	}

	// Stray upload directory without session.json (interrupted creation).
	strayID := newTestUUID(t)
	strayDir := filepath.Join(e.uploadsDir, strayID)
	mustWriteFile(t, filepath.Join(strayDir, "chunks", "0.part"), "stray")

	// Leftovers inside the active session.
	mustWriteFile(t, e.chunkPartPath(id, 0), "partial-recorded")
	mustWriteFile(t, e.chunkPartPath(id, 1), "partial-new")
	mustWriteFile(t, e.stagingPath(id), "staging")
	mustWriteFile(t, e.sessionFile(id)+".tmp", "atomic-temp")
	mustWriteFile(t, e.chunkPath(id, 2), "unrecorded-chunk")
	mustWriteFile(t, filepath.Join(e.metadataDir, newTestUUID(t)+".json.tmp"), "metadata-temp")

	report, err := e.Reconcile(ctx)
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.StrayUploadDirsRemoved != 1 || report.TempFilesRemoved != 6 {
		t.Fatalf("report = %+v, want stray=1 temp=6", report)
	}
	if report.OrphanObjectsRemoved != 0 || report.DeletedObjectsRemoved != 0 ||
		report.OrphanAttachmentsRemoved != 0 || report.MetadataMarkedDeleted != 0 ||
		report.QuotaBytesReleased != 0 || len(report.InconsistentSessions) != 0 || len(report.InconsistentAttachments) != 0 {
		t.Fatalf("unexpected report fields: %+v", report)
	}
	if report.Empty() {
		t.Fatal("report.Empty() = true after cleanup")
	}
	mustNotExist(t, strayDir, "stray upload dir")
	mustNotExist(t, e.chunkPartPath(id, 0), "recorded-index part file")
	mustNotExist(t, e.chunkPartPath(id, 1), "new-index part file")
	mustNotExist(t, e.stagingPath(id), "staging file")
	mustNotExist(t, e.sessionFile(id)+".tmp", "session temp file")
	mustNotExist(t, e.chunkPath(id, 2), "unrecorded chunk")
	if _, err := os.Stat(e.chunkPath(id, 0)); err != nil {
		t.Fatalf("recorded chunk was removed: %v", err)
	}
	if entries, err := os.ReadDir(e.metadataDir); err != nil || len(entries) != 0 {
		t.Fatalf("metadata dir entries = %v, err=%v", entries, err)
	}

	// The active session still resumes and completes normally.
	snap, err := e.GetSession(ctx, id)
	if err != nil || snap.UploadedBytes != reconcileSmallTotal || len(snap.ReceivedChunkIndexes) != 1 {
		t.Fatalf("session after reconcile = %+v, err=%v", snap, err)
	}
	result := completeOK(t, e, id, CompleteRequest{
		TotalBytes: int64Ptr(reconcileSmallTotal),
		SHA256Hex:  testSmallFileSHA(req.ChunkSize),
	})
	if result.SizeBytes != reconcileSmallTotal {
		t.Fatalf("complete result = %+v", result)
	}

	again, err := e.Reconcile(ctx)
	if err != nil || !again.Empty() {
		t.Fatalf("second reconcile = %+v, err=%v, want empty", again, err)
	}
}

func TestReconcileCleansTerminalSessionTempFiles(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e := newTestEngine(t, root, clock, nil)
	ctx := context.Background()

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(reconcileSmallTotal)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID
	if _, err := writeChunkPattern(e, id, 0, reconcileSmallTotal); err != nil {
		t.Fatalf("write chunk: %v", err)
	}
	if err := e.Abort(ctx, id); err != nil {
		t.Fatalf("Abort: %v", err)
	}
	// Recreate terminal-session leftovers a crash could have left behind.
	mustWriteFile(t, e.chunkPath(id, 0), "temp-chunk")
	mustWriteFile(t, e.chunkPartPath(id, 1), "temp-part")
	mustWriteFile(t, e.stagingPath(id), "staging")
	mustWriteFile(t, e.sessionFile(id)+".tmp", "atomic-temp")

	report, err := e.Reconcile(ctx)
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.TempFilesRemoved != 4 {
		t.Fatalf("report.TempFilesRemoved = %d, want 4 (%+v)", report.TempFilesRemoved, report)
	}
	if report.StrayUploadDirsRemoved != 0 || len(report.InconsistentSessions) != 0 || len(report.InconsistentAttachments) != 0 {
		t.Fatalf("unexpected report: %+v", report)
	}
	if _, err := os.Stat(e.chunksDir(id)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("terminal chunks dir still exists (err=%v)", err)
	}
	mustNotExist(t, e.stagingPath(id), "staging file")
	mustNotExist(t, e.sessionFile(id)+".tmp", "session temp file")
	if _, err := os.Stat(e.sessionFile(id)); err != nil {
		t.Fatalf("terminal session.json was removed: %v", err)
	}
	snap, err := e.GetSession(ctx, id)
	if err != nil || snap.Status != StatusAborted || snap.UploadedBytes != 0 {
		t.Fatalf("terminal session after reconcile = %+v, err=%v", snap, err)
	}
	again, err := e.Reconcile(ctx)
	if err != nil || !again.Empty() {
		t.Fatalf("second reconcile = %+v, err=%v, want empty", again, err)
	}

	// Completed sessions keep their metadata and attachment reachable.
	_, completed := completeSmallPatternSession(t, e, reconcileSmallTotal)
	third, err := e.Reconcile(ctx)
	if err != nil || !third.Empty() {
		t.Fatalf("reconcile after completion = %+v, err=%v, want empty", third, err)
	}
	dl, err := e.OpenDownload(ctx, completed.AttachmentID, "")
	if err != nil {
		t.Fatalf("download after reconcile: %v", err)
	}
	_ = dl.Close()
}

func TestReconcileRemovesOrphanObjectsAndDeletedObjectFiles(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e := newTestEngine(t, root, clock, nil)
	ctx := context.Background()

	_, live := completeSmallPatternSession(t, e, reconcileSmallTotal)
	_, deleted := completeSmallPatternSession(t, e, reconcileSmallTotal)
	if err := e.DeleteAttachment(ctx, deleted.AttachmentID); err != nil {
		t.Fatalf("DeleteAttachment: %v", err)
	}
	// Residual bytes for a tombstoned attachment and an object with no
	// metadata record at all.
	mustWriteFile(t, e.objectPath(deleted.AttachmentID), "residual-deleted-bytes")
	orphanID := newTestUUID(t)
	mustWriteFile(t, e.objectPath(orphanID), "orphan-bytes")

	report, err := e.Reconcile(ctx)
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.DeletedObjectsRemoved != 1 || report.OrphanObjectsRemoved != 1 {
		t.Fatalf("report = %+v, want deletedObjects=1 orphanObjects=1", report)
	}
	if report.OrphanAttachmentsRemoved != 0 || report.MetadataMarkedDeleted != 0 ||
		report.TempFilesRemoved != 0 || report.StrayUploadDirsRemoved != 0 ||
		report.QuotaBytesReleased != 0 {
		t.Fatalf("unexpected report: %+v", report)
	}
	mustNotExist(t, e.objectPath(deleted.AttachmentID), "deleted attachment object")
	mustNotExist(t, e.objectPath(orphanID), "orphan object")
	if _, err := os.Stat(e.objectPath(live.AttachmentID)); err != nil {
		t.Fatalf("live attachment object was removed: %v", err)
	}
	dl, err := e.OpenDownload(ctx, live.AttachmentID, "")
	if err != nil {
		t.Fatalf("live download after reconcile: %v", err)
	}
	_ = dl.Close()
	if err := e.DeleteAttachment(ctx, deleted.AttachmentID); CodeOf(err) != CodeNotFound {
		t.Fatalf("deleted attachment delete code = %q, err=%v, want not_found", CodeOf(err), err)
	}
	again, err := e.Reconcile(ctx)
	if err != nil || !again.Empty() {
		t.Fatalf("second reconcile = %+v, err=%v, want empty", again, err)
	}
}

func TestReconcileMarksMetadataDeletedWhenObjectMissing(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e1 := newTestEngine(t, root, clock, nil)
	ctx := context.Background()

	_, result := completeSmallPatternSession(t, e1, reconcileSmallTotal)
	if err := os.Remove(e1.objectPath(result.AttachmentID)); err != nil {
		t.Fatalf("remove object: %v", err)
	}

	recorder := &quotaRecorder{}
	e2 := newTestEngine(t, root, clock, func(cfg *Config) {
		cfg.OnQuotaRelease = recorder.record
	})
	report, err := e2.Reconcile(ctx)
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.MetadataMarkedDeleted != 1 || report.QuotaBytesReleased != reconcileSmallTotal {
		t.Fatalf("report = %+v, want markedDeleted=1 released=%d", report, reconcileSmallTotal)
	}
	if report.OrphanObjectsRemoved != 0 || report.OrphanAttachmentsRemoved != 0 ||
		report.DeletedObjectsRemoved != 0 || report.TempFilesRemoved != 0 {
		t.Fatalf("unexpected report: %+v", report)
	}
	releases := recorder.snapshot()
	if len(releases) != 1 {
		t.Fatalf("quota releases = %+v, want 1", releases)
	}
	want := QuotaRelease{
		ServerID:     testServerID,
		ChannelID:    testChannelID,
		UploaderID:   testUploaderID,
		AttachmentID: result.AttachmentID,
		Bytes:        reconcileSmallTotal,
		Reason:       ReleaseReasonDeleted,
	}
	if releases[0] != want {
		t.Fatalf("quota release = %+v, want %+v", releases[0], want)
	}
	if _, err := e2.OpenDownload(ctx, result.AttachmentID, ""); CodeOf(err) != CodeNotFound {
		t.Fatalf("download code = %q, err=%v, want not_found", CodeOf(err), err)
	}
	if err := e2.DeleteAttachment(ctx, result.AttachmentID); CodeOf(err) != CodeNotFound {
		t.Fatalf("delete code = %q, err=%v, want not_found", CodeOf(err), err)
	}
	// The tombstone is persisted: a fresh engine sees DeletedAt and stays
	// silent on reconcile.
	data, err := os.ReadFile(e2.metadataPath(result.AttachmentID))
	if err != nil {
		t.Fatalf("read persisted metadata: %v", err)
	}
	var persisted attachmentRecord
	if err := json.Unmarshal(data, &persisted); err != nil {
		t.Fatalf("decode metadata: %v", err)
	}
	if persisted.DeletedAt == nil {
		t.Fatalf("persisted DeletedAt = nil, want tombstone timestamp")
	}
	e3 := newTestEngine(t, root, clock, nil)
	again, err := e3.Reconcile(ctx)
	if err != nil || !again.Empty() {
		t.Fatalf("reopen reconcile = %+v, err=%v, want empty", again, err)
	}
}

func TestReconcileRemovesUnreferencedOrphanAttachment(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e1 := newTestEngine(t, root, clock, nil)
	ctx := context.Background()

	sessionID, result := completeSmallPatternSession(t, e1, reconcileSmallTotal)
	// Simulate a crash after metadata persist but before the session was
	// marked completed: roll the persisted session back to a clean active
	// state with no attachment reference and no chunks.
	data, err := os.ReadFile(e1.sessionFile(sessionID))
	if err != nil {
		t.Fatalf("read session: %v", err)
	}
	var st sessionState
	if err := json.Unmarshal(data, &st); err != nil {
		t.Fatalf("decode session: %v", err)
	}
	st.Status = StatusActive
	st.AttachmentID = ""
	st.CommittedAt = ""
	st.Chunks = []chunkRecord{}
	st.UploadedBytes = 0
	st.ReservedBytes = 0
	encoded, err := json.MarshalIndent(&st, "", "  ")
	if err != nil {
		t.Fatalf("encode session: %v", err)
	}
	if err := os.WriteFile(e1.sessionFile(sessionID), append(encoded, '\n'), 0o600); err != nil {
		t.Fatalf("write session: %v", err)
	}

	recorder := &quotaRecorder{}
	e2 := newTestEngine(t, root, clock, func(cfg *Config) {
		cfg.OnQuotaRelease = recorder.record
	})
	report, err := e2.Reconcile(ctx)
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.OrphanAttachmentsRemoved != 1 || report.QuotaBytesReleased != reconcileSmallTotal {
		t.Fatalf("report = %+v, want orphanAttachments=1 released=%d", report, reconcileSmallTotal)
	}
	if report.OrphanObjectsRemoved != 0 || report.DeletedObjectsRemoved != 0 ||
		report.MetadataMarkedDeleted != 0 || report.TempFilesRemoved != 0 {
		t.Fatalf("unexpected report: %+v", report)
	}
	mustNotExist(t, e2.objectPath(result.AttachmentID), "orphan attachment object")
	mustNotExist(t, e2.metadataPath(result.AttachmentID), "orphan attachment metadata")
	if _, err := e2.OpenDownload(ctx, result.AttachmentID, ""); CodeOf(err) != CodeNotFound {
		t.Fatalf("download code = %q, err=%v, want not_found", CodeOf(err), err)
	}
	releases := recorder.snapshot()
	if len(releases) != 1 {
		t.Fatalf("quota releases = %+v, want 1", releases)
	}
	if releases[0].Reason != ReleaseReasonReconciled || releases[0].Bytes != reconcileSmallTotal ||
		releases[0].AttachmentID != result.AttachmentID || releases[0].ServerID != testServerID ||
		releases[0].ChannelID != testChannelID || releases[0].UploaderID != testUploaderID {
		t.Fatalf("quota release = %+v", releases[0])
	}
	snap, err := e2.GetSession(ctx, sessionID)
	if err != nil || snap.Status != StatusActive || snap.UploadedBytes != 0 || len(snap.ReceivedChunkIndexes) != 0 {
		t.Fatalf("rolled-back session after reconcile = %+v, err=%v", snap, err)
	}
	again, err := e2.Reconcile(ctx)
	if err != nil || !again.Empty() {
		t.Fatalf("second reconcile = %+v, err=%v, want empty", again, err)
	}
}

func TestReconcileReportsInconsistenciesWithoutModifying(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e := newTestEngine(t, root, clock, nil)
	ctx := context.Background()

	// Active session whose recorded chunk was lost externally.
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(reconcileSmallTotal)
	missingChunkSession := createSessionOK(t, e, req)
	if _, err := writeChunkPattern(e, missingChunkSession.UploadSessionID, 0, reconcileSmallTotal); err != nil {
		t.Fatalf("write missing chunk: %v", err)
	}
	if err := os.Remove(e.chunkPath(missingChunkSession.UploadSessionID, 0)); err != nil {
		t.Fatalf("remove chunk: %v", err)
	}

	// Active session whose recorded chunk was truncated externally.
	wrongSizeSession := createSessionOK(t, e, req)
	if _, err := writeChunkPattern(e, wrongSizeSession.UploadSessionID, 0, reconcileSmallTotal); err != nil {
		t.Fatalf("write wrong-size chunk: %v", err)
	}
	chunkPath := e.chunkPath(wrongSizeSession.UploadSessionID, 0)
	if err := os.Truncate(chunkPath, reconcileSmallTotal-3); err != nil {
		t.Fatalf("truncate chunk: %v", err)
	}

	// Referenced attachment whose object size no longer matches metadata.
	_, attachment := completeSmallPatternSession(t, e, reconcileSmallTotal)
	if err := os.Truncate(e.objectPath(attachment.AttachmentID), reconcileSmallTotal-4); err != nil {
		t.Fatalf("truncate object: %v", err)
	}

	report, err := e.Reconcile(ctx)
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if report.Empty() {
		t.Fatal("report.Empty() = true with inconsistencies")
	}
	wantSessions := []string{missingChunkSession.UploadSessionID, wrongSizeSession.UploadSessionID}
	// InconsistentSessions follows directory order; compare as sets.
	gotSessions := map[string]bool{}
	for _, id := range report.InconsistentSessions {
		gotSessions[id] = true
	}
	for _, id := range wantSessions {
		if !gotSessions[id] {
			t.Fatalf("InconsistentSessions = %v, missing %s", report.InconsistentSessions, id)
		}
	}
	if len(report.InconsistentSessions) != len(wantSessions) {
		t.Fatalf("InconsistentSessions = %v, want %v", report.InconsistentSessions, wantSessions)
	}
	if len(report.InconsistentAttachments) != 1 || report.InconsistentAttachments[0] != attachment.AttachmentID {
		t.Fatalf("InconsistentAttachments = %v, want [%s]", report.InconsistentAttachments, attachment.AttachmentID)
	}
	if report.TempFilesRemoved != 0 || report.OrphanObjectsRemoved != 0 ||
		report.OrphanAttachmentsRemoved != 0 || report.MetadataMarkedDeleted != 0 ||
		report.DeletedObjectsRemoved != 0 || report.StrayUploadDirsRemoved != 0 {
		t.Fatalf("unexpected cleanup counts: %+v", report)
	}
	// Mismatching files are preserved as evidence; sessions are unchanged.
	if info, err := os.Stat(chunkPath); err != nil || info.Size() != reconcileSmallTotal-3 {
		t.Fatalf("truncated chunk was modified: info=%v err=%v", info, err)
	}
	mustNotExist(t, e.chunkPath(missingChunkSession.UploadSessionID, 0), "missing chunk")
	snap, err := e.GetSession(ctx, wrongSizeSession.UploadSessionID)
	if err != nil || snap.UploadedBytes != reconcileSmallTotal || len(snap.ReceivedChunkIndexes) != 1 {
		t.Fatalf("inconsistent session changed: %+v, err=%v", snap, err)
	}
	if _, err := e.OpenDownload(ctx, attachment.AttachmentID, ""); CodeOf(err) != CodeInternalError {
		t.Fatalf("download inconsistent attachment code = %q, err=%v, want internal_error", CodeOf(err), err)
	}
}

func TestReconcileNoOpOnConsistentStoreAndIgnoresUnknownEntries(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e := newTestEngine(t, root, clock, nil)
	ctx := context.Background()

	// One completed attachment (referenced), one deleted attachment tombstone
	// and one active partial session form a consistent store.
	_, live := completeSmallPatternSession(t, e, reconcileSmallTotal)
	_, deleted := completeSmallPatternSession(t, e, reconcileSmallTotal)
	if err := e.DeleteAttachment(ctx, deleted.AttachmentID); err != nil {
		t.Fatalf("DeleteAttachment: %v", err)
	}
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(reconcileSmallTotal)
	active := createSessionOK(t, e, req)

	// Unknown entries are not part of the storage layout and must be left
	// alone rather than deleted.
	unknownObject := filepath.Join(e.objectsDir, "operator-notes.txt")
	unknownMetadata := filepath.Join(e.metadataDir, "README")
	unknownUpload := filepath.Join(e.uploadsDir, "keep.tmp")
	mustWriteFile(t, unknownObject, "keep")
	mustWriteFile(t, unknownMetadata, "keep")
	mustWriteFile(t, unknownUpload, "keep")

	report, err := e.Reconcile(ctx)
	if err != nil {
		t.Fatalf("Reconcile: %v", err)
	}
	if !report.Empty() {
		t.Fatalf("report = %+v, want empty on consistent store", report)
	}
	for _, path := range []string{unknownObject, unknownMetadata, unknownUpload} {
		if _, err := os.Stat(path); err != nil {
			t.Fatalf("unknown entry %s was removed: %v", path, err)
		}
	}
	if _, err := os.Stat(e.objectPath(live.AttachmentID)); err != nil {
		t.Fatalf("live object removed: %v", err)
	}
	dl, err := e.OpenDownload(ctx, live.AttachmentID, "")
	if err != nil {
		t.Fatalf("live download: %v", err)
	}
	_ = dl.Close()
	if _, err := os.Stat(e.metadataPath(deleted.AttachmentID)); err != nil {
		t.Fatalf("deleted tombstone metadata removed: %v", err)
	}
	snap, err := e.GetSession(ctx, active.UploadSessionID)
	if err != nil || snap.Status != StatusActive {
		t.Fatalf("active session changed: %+v, err=%v", snap, err)
	}
}

func TestReconcileRefusesCanceledContext(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e := newTestEngine(t, root, clock, nil)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	report, err := e.Reconcile(ctx)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("Reconcile error = %v, want context.Canceled", err)
	}
	if !reflect.DeepEqual(report, ReconcileReport{}) {
		t.Fatalf("report = %+v, want zero value", report)
	}
}
