package hostdata

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

func TestQuotaExceededErrorMapping(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	engine, err := filetransfer.NewEngine(filetransfer.Config{
		RootDir: root,
		Clock:   clock.Now,
		Quota: func(ctx context.Context, req filetransfer.QuotaRequest) error {
			return errors.New("quota denied for " + root)
		},
	})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	env := newTestEnvFrom(t, clock, engine, root, testUploadSecret, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize, testChunkSize)
	rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), createBody("report.pdf", "application/pdf", f.total, f.sha256Hex)))
	assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "quota_exceeded")
	env.assertNoLeak(rec, token)
	if strings.Contains(rec.Body.String(), "quota denied") {
		t.Fatalf("quota error leaked cause: %s", rec.Body.String())
	}
}

func assertRFC3339UTC(t *testing.T, value string) time.Time {
	t.Helper()
	parsed, err := time.Parse(time.RFC3339Nano, value)
	if err != nil {
		t.Fatalf("timestamp %q is not RFC3339: %v", value, err)
	}
	if !strings.HasSuffix(value, "Z") {
		t.Fatalf("timestamp %q must end with Z", value)
	}
	return parsed
}

func TestUploadLifecycleAndDownload(t *testing.T) {
	env := newTestEnv(t, func(cfg *Config) { cfg.AttachmentPolicy = allowPolicy() })
	token := env.token(nil)
	f := newTestFile(testChunkSize+4096, testChunkSize)
	expectedContent := append(append([]byte{}, f.chunks[0]...), f.chunks[1]...)

	// 1. Create the upload session.
	session := env.mustCreate(token, newTestUUID(t), "report.pdf", "application/pdf", f)
	if !filetransfer.IsUUIDv7(session.UploadSessionID) {
		t.Fatalf("uploadSessionId = %q", session.UploadSessionID)
	}
	if session.ServerID != testServerID || session.ChannelID != testChannelID || session.UploaderID != testUserID {
		t.Fatalf("session ownership fields = %+v", session)
	}
	if session.Status != filetransfer.StatusActive {
		t.Fatalf("status = %q, want active", session.Status)
	}
	if session.MaxBytes != filetransfer.MaxUploadBytes || session.ChunkSize != testChunkSize {
		t.Fatalf("limits = max %d chunk %d", session.MaxBytes, session.ChunkSize)
	}
	if session.TotalBytes == nil || *session.TotalBytes != f.total {
		t.Fatalf("totalBytes = %v, want %d", session.TotalBytes, f.total)
	}
	if session.UploadedBytes != 0 || len(session.ReceivedChunkIndexes) != 0 {
		t.Fatalf("new session progress uploaded=%d indexes=%v", session.UploadedBytes, session.ReceivedChunkIndexes)
	}
	createdAt := assertRFC3339UTC(t, session.CreatedAt)
	expiresAt := assertRFC3339UTC(t, session.ExpiresAt)
	if expiresAt.Sub(createdAt) != filetransfer.DefaultSessionTTL {
		t.Fatalf("session TTL = %v, want %v", expiresAt.Sub(createdAt), filetransfer.DefaultSessionTTL)
	}
	sessionPath := "/v1/host/uploads/" + session.UploadSessionID

	// 2. Out-of-order: final short chunk first.
	res1 := env.mustPutChunk(token, session.UploadSessionID, 1, f.chunks[1], f.hashes[1])
	if res1.ChunkIndex != 1 || res1.ChunkSizeBytes != int64(len(f.chunks[1])) || res1.UploadedBytes != int64(len(f.chunks[1])) {
		t.Fatalf("chunk 1 result = %+v", res1)
	}
	// Duplicate chunk with the same digest is an idempotent success.
	dup := env.mustPutChunk(token, session.UploadSessionID, 1, f.chunks[1], f.hashes[1])
	if dup != res1 {
		t.Fatalf("duplicate chunk result = %+v, want %+v", dup, res1)
	}
	// Same index with a different digest is a conflict.
	otherChunk := append([]byte(nil), f.chunks[1]...)
	otherChunk[0] ^= 0xff
	req := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 1), bytes.NewReader(otherChunk))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Chunk-Sha256", testSHA256Hex(otherChunk))
	rec := env.do(req)
	env.assertNoLeak(rec, token)
	assertAPIError(t, rec, http.StatusConflict, "conflict")

	// Then chunk 0.
	res0 := env.mustPutChunk(token, session.UploadSessionID, 0, f.chunks[0], f.hashes[0])
	if res0.ChunkIndex != 0 || res0.ChunkSizeBytes != testChunkSize || res0.UploadedBytes != f.total {
		t.Fatalf("chunk 0 result = %+v", res0)
	}

	// 3. Resume state via GET.
	rec = env.do(env.jsonRequest(http.MethodGet, sessionPath, token, "", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET session status = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertStandardHeaders(t, rec)
	var progress filetransfer.UploadSession
	decodeStrictJSON(t, rec.Body.Bytes(), &progress)
	if progress.Status != filetransfer.StatusActive || progress.UploadedBytes != f.total {
		t.Fatalf("progress = %+v", progress)
	}
	if len(progress.ReceivedChunkIndexes) != 2 || progress.ReceivedChunkIndexes[0] != 0 || progress.ReceivedChunkIndexes[1] != 1 {
		t.Fatalf("receivedChunkIndexes = %v, want [0 1]", progress.ReceivedChunkIndexes)
	}

	// Another user's token can neither read nor mutate the session.
	otherToken := env.token(func(c *uploadClaims) { c.UserID = testOtherUserID })
	rec = env.do(env.jsonRequest(http.MethodGet, sessionPath, otherToken, "", nil))
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")
	env.assertNoLeak(rec, otherToken)

	rec = env.do(env.jsonRequest(http.MethodDelete, sessionPath, otherToken, "", nil))
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")

	otherChunkReq := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), bytes.NewReader(f.chunks[0]))
	otherChunkReq.Header.Set("Authorization", "Bearer "+otherToken)
	otherChunkReq.Header.Set("X-Chunk-Sha256", f.hashes[0])
	rec = env.do(otherChunkReq)
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")

	rec = env.do(env.jsonRequest(http.MethodPost, sessionPath+"/complete", otherToken, newTestUUID(t), completeBody("report.pdf", "application/pdf", f.total, f.sha256Hex)))
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")

	// A token for another channel of the same server is also rejected.
	otherChannelToken := env.token(func(c *uploadClaims) { c.ChannelID = testOtherChannelID })
	rec = env.do(env.jsonRequest(http.MethodGet, sessionPath, otherChannelToken, "", nil))
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")

	// 4. Completion precondition failures leave the session active.
	rec = env.do(env.jsonRequest(http.MethodPost, sessionPath+"/complete", token, newTestUUID(t), completeBody("report.pdf", "application/pdf", f.total, strings.Repeat("0", 64))))
	assertAPIError(t, rec, http.StatusPreconditionFailed, "precondition_failed")
	rec = env.do(env.jsonRequest(http.MethodPost, sessionPath+"/complete", token, newTestUUID(t), completeBody("report.pdf", "application/pdf", f.total+1, f.sha256Hex)))
	assertAPIError(t, rec, http.StatusPreconditionFailed, "precondition_failed")
	rec = env.do(env.jsonRequest(http.MethodGet, sessionPath, token, "", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("session after failed complete status = %d", rec.Code)
	}

	// 5. Successful atomic commit.
	complete := env.mustComplete(token, newTestUUID(t), session.UploadSessionID, "report.pdf", "application/pdf", f)
	if !filetransfer.IsUUIDv7(complete.AttachmentID) {
		t.Fatalf("attachmentId = %q", complete.AttachmentID)
	}
	if complete.SizeBytes != f.total || complete.SHA256Hex != f.sha256Hex || complete.MimeType != "application/pdf" || complete.Filename != "report.pdf" {
		t.Fatalf("complete result = %+v", complete)
	}
	assertRFC3339UTC(t, complete.CommittedAt)

	rec = env.do(env.jsonRequest(http.MethodGet, sessionPath, token, "", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("completed session GET status = %d; body=%s", rec.Code, rec.Body.String())
	}
	var completedSession filetransfer.UploadSession
	decodeStrictJSON(t, rec.Body.Bytes(), &completedSession)
	if completedSession.Status != filetransfer.StatusCompleted {
		t.Fatalf("completed session status = %q", completedSession.Status)
	}

	// Completing an already completed session with the same parameters replays.
	replay := env.mustComplete(token, newTestUUID(t), session.UploadSessionID, "report.pdf", "application/pdf", f)
	if replay != complete {
		t.Fatalf("idempotent complete = %+v, want %+v", replay, complete)
	}

	// Aborting a completed session is a conflict.
	rec = env.do(env.jsonRequest(http.MethodDelete, sessionPath, token, "", nil))
	assertAPIError(t, rec, http.StatusConflict, "conflict")

	// 6. Full download.
	attachmentPath := "/v1/host/attachments/" + complete.AttachmentID
	downloadReq := env.jsonRequest(http.MethodGet, attachmentPath, "", "", nil)
	rec = env.do(downloadReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertStandardHeaders(t, rec)
	hdr := rec.Header()
	if hdr.Get("Content-Type") != "application/pdf" {
		t.Fatalf("Content-Type = %q", hdr.Get("Content-Type"))
	}
	if hdr.Get("Content-Length") != int64String(f.total) {
		t.Fatalf("Content-Length = %q, want %d", hdr.Get("Content-Length"), f.total)
	}
	if hdr.Get("Accept-Ranges") != "bytes" {
		t.Fatalf("Accept-Ranges = %q", hdr.Get("Accept-Ranges"))
	}
	if hdr.Get("ETag") != `"`+f.sha256Hex+`"` {
		t.Fatalf("ETag = %q", hdr.Get("ETag"))
	}
	wantDisposition := `attachment; filename="report.pdf"; filename*=UTF-8''report.pdf`
	if hdr.Get("Content-Disposition") != wantDisposition {
		t.Fatalf("Content-Disposition = %q, want %q", hdr.Get("Content-Disposition"), wantDisposition)
	}
	if hdr.Get("Content-Range") != "" {
		t.Fatalf("full download must not send Content-Range, got %q", hdr.Get("Content-Range"))
	}
	if !bytes.Equal(rec.Body.Bytes(), expectedContent) {
		t.Fatalf("download body mismatch: got %d bytes, want %d", rec.Body.Len(), len(expectedContent))
	}

	// 7. Single Range download (206).
	req = httptest.NewRequest(http.MethodGet, attachmentPath, nil)
	req.Header.Set("Range", "bytes=5-9")
	rec = env.do(req)
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("range status = %d, want 206; body=%s", rec.Code, rec.Body.String())
	}
	assertStandardHeaders(t, rec)
	hdr = rec.Header()
	if hdr.Get("Content-Range") != "bytes 5-9/"+int64String(f.total) {
		t.Fatalf("Content-Range = %q", hdr.Get("Content-Range"))
	}
	if hdr.Get("Content-Length") != "5" {
		t.Fatalf("range Content-Length = %q, want 5", hdr.Get("Content-Length"))
	}
	if hdr.Get("Accept-Ranges") != "bytes" || hdr.Get("ETag") != `"`+f.sha256Hex+`"` || hdr.Get("Content-Disposition") != wantDisposition {
		t.Fatalf("range headers = %v", hdr)
	}
	if !bytes.Equal(rec.Body.Bytes(), expectedContent[5:10]) {
		t.Fatalf("range body = %x, want %x", rec.Body.Bytes(), expectedContent[5:10])
	}

	// Suffix range.
	req = httptest.NewRequest(http.MethodGet, attachmentPath, nil)
	req.Header.Set("Range", "bytes=-4")
	rec = env.do(req)
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("suffix range status = %d; body=%s", rec.Code, rec.Body.String())
	}
	wantSuffixStart := f.total - 4
	if hdr := rec.Header(); hdr.Get("Content-Range") != "bytes "+int64String(wantSuffixStart)+"-"+int64String(f.total-1)+"/"+int64String(f.total) {
		t.Fatalf("suffix Content-Range = %q", hdr.Get("Content-Range"))
	}
	if !bytes.Equal(rec.Body.Bytes(), expectedContent[wantSuffixStart:]) {
		t.Fatalf("suffix range body mismatch")
	}

	// 8. Invalid ranges return 416 with Content-Range: bytes */size.
	for _, rangeValue := range []string{
		"bytes=" + int64String(f.total) + "-",
		"bytes=0-1,2-3",
		"bytes=9-5",
		"items=0-1",
		"bytes=abc",
	} {
		req = httptest.NewRequest(http.MethodGet, attachmentPath, nil)
		req.Header.Set("Range", rangeValue)
		rec = env.do(req)
		assertAPIError(t, rec, http.StatusRequestedRangeNotSatisfiable, "range_not_satisfiable")
		if got := rec.Header().Get("Content-Range"); got != "bytes */"+int64String(f.total) {
			t.Fatalf("range %q Content-Range = %q, want bytes */%d", rangeValue, got, f.total)
		}
		env.assertNoLeak(rec, token)
	}
	// Multiple Range headers are joined and rejected as multi-range.
	req = httptest.NewRequest(http.MethodGet, attachmentPath, nil)
	req.Header.Add("Range", "bytes=0-1")
	req.Header.Add("Range", "bytes=2-3")
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusRequestedRangeNotSatisfiable, "range_not_satisfiable")

	// HEAD is not part of the contract and must receive 405 with Allow.
	rec = env.do(httptest.NewRequest(http.MethodHead, attachmentPath, nil))
	assertAPIError(t, rec, http.StatusMethodNotAllowed, "method_not_allowed")
	if got := rec.Header().Get("Allow"); got != "GET, DELETE" {
		t.Fatalf("Allow = %q, want GET, DELETE", got)
	}

	// 9. Delete the attachment (policy allows).
	rec = env.do(env.jsonRequest(http.MethodDelete, attachmentPath, "", "", nil))
	if rec.Code != http.StatusNoContent {
		t.Fatalf("DELETE attachment status = %d, want 204; body=%s", rec.Code, rec.Body.String())
	}
	if rec.Body.Len() != 0 {
		t.Fatalf("204 response must have no body, got %q", rec.Body.String())
	}
	assertStandardHeaders(t, rec)
	// Download and delete after removal report not_found.
	rec = env.do(env.jsonRequest(http.MethodGet, attachmentPath, "", "", nil))
	assertAPIError(t, rec, http.StatusNotFound, "not_found")
	rec = env.do(env.jsonRequest(http.MethodDelete, attachmentPath, "", "", nil))
	assertAPIError(t, rec, http.StatusNotFound, "not_found")
}

func int64String(v int64) string {
	b, _ := json.Marshal(v)
	return string(b)
}

func TestAbortUploadSession(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+4096, testChunkSize)
	session := env.mustCreate(token, newTestUUID(t), "note.txt", "text/plain", f)
	_ = env.mustPutChunk(token, session.UploadSessionID, 0, f.chunks[0], f.hashes[0])
	path := "/v1/host/uploads/" + session.UploadSessionID

	rec := env.do(env.jsonRequest(http.MethodDelete, path, token, "", nil))
	if rec.Code != http.StatusNoContent {
		t.Fatalf("abort status = %d, want 204; body=%s", rec.Code, rec.Body.String())
	}
	if rec.Body.Len() != 0 {
		t.Fatalf("204 response must have no body, got %q", rec.Body.String())
	}
	assertStandardHeaders(t, rec)

	// Aborting again is idempotent.
	rec = env.do(env.jsonRequest(http.MethodDelete, path, token, "", nil))
	if rec.Code != http.StatusNoContent {
		t.Fatalf("second abort status = %d, want 204; body=%s", rec.Code, rec.Body.String())
	}

	// The session reports aborted, and chunks/complete conflict.
	rec = env.do(env.jsonRequest(http.MethodGet, path, token, "", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET aborted status = %d; body=%s", rec.Code, rec.Body.String())
	}
	var snapshot filetransfer.UploadSession
	decodeStrictJSON(t, rec.Body.Bytes(), &snapshot)
	if snapshot.Status != filetransfer.StatusAborted || snapshot.UploadedBytes != 0 || len(snapshot.ReceivedChunkIndexes) != 0 {
		t.Fatalf("aborted snapshot = %+v", snapshot)
	}

	chunkReq := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 1), bytes.NewReader(f.chunks[1]))
	chunkReq.Header.Set("Authorization", "Bearer "+token)
	chunkReq.Header.Set("X-Chunk-Sha256", f.hashes[1])
	rec = env.do(chunkReq)
	assertAPIError(t, rec, http.StatusConflict, "conflict")

	rec = env.do(env.jsonRequest(http.MethodPost, path+"/complete", token, newTestUUID(t), completeBody("note.txt", "text/plain", f.total, f.sha256Hex)))
	assertAPIError(t, rec, http.StatusConflict, "conflict")
}

func TestSessionExpiry(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+10, testChunkSize)
	session := env.mustCreate(token, newTestUUID(t), "note.txt", "text/plain", f)
	path := "/v1/host/uploads/" + session.UploadSessionID

	// Move past both the session TTL (24h) and the upload token TTL (15m).
	env.clock.Advance(filetransfer.DefaultSessionTTL + time.Minute)
	freshToken := env.token(nil)
	rec := env.do(env.jsonRequest(http.MethodGet, path, freshToken, "", nil))
	assertAPIError(t, rec, http.StatusUnauthorized, "expired")

	chunkReq := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), bytes.NewReader(f.chunks[0]))
	chunkReq.Header.Set("Authorization", "Bearer "+freshToken)
	chunkReq.Header.Set("X-Chunk-Sha256", f.hashes[0])
	rec = env.do(chunkReq)
	assertAPIError(t, rec, http.StatusUnauthorized, "expired")

	rec = env.do(env.jsonRequest(http.MethodPost, path+"/complete", freshToken, newTestUUID(t), completeBody("note.txt", "text/plain", f.total, f.sha256Hex)))
	assertAPIError(t, rec, http.StatusUnauthorized, "expired")

	rec = env.do(env.jsonRequest(http.MethodDelete, path, freshToken, "", nil))
	assertAPIError(t, rec, http.StatusUnauthorized, "expired")
}

func TestNotFoundSessionPaths(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	missing := newTestUUID(t)
	path := "/v1/host/uploads/" + missing

	rec := env.do(env.jsonRequest(http.MethodGet, path, token, "", nil))
	assertAPIError(t, rec, http.StatusNotFound, "not_found")

	chunkReq := httptest.NewRequest(http.MethodPut, env.chunkURL(missing, 0), bytes.NewReader([]byte("x")))
	chunkReq.Header.Set("Authorization", "Bearer "+token)
	chunkReq.Header.Set("X-Chunk-Sha256", testSHA256Hex([]byte("x")))
	rec = env.do(chunkReq)
	assertAPIError(t, rec, http.StatusNotFound, "not_found")

	rec = env.do(env.jsonRequest(http.MethodPost, path+"/complete", token, newTestUUID(t), completeBody("note.txt", "text/plain", 1, strings.Repeat("0", 64))))
	assertAPIError(t, rec, http.StatusNotFound, "not_found")

	rec = env.do(env.jsonRequest(http.MethodDelete, path, token, "", nil))
	assertAPIError(t, rec, http.StatusNotFound, "not_found")
}
