package hostdata

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

func TestUploadRejectsChunkWithWrongBinarySignature(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	content := bytes.Repeat([]byte("A"), int(testChunkSize))
	sha := testSHA256Hex(content)
	valid := append([]byte("%PDF-1.7\n"), bytes.Repeat([]byte("B"), int(testChunkSize)-9)...)
	validSHA := testSHA256Hex(valid)
	f := testFile{total: int64(len(content)), chunkSize: testChunkSize, sha256Hex: validSHA}
	session := env.mustCreate(token, newTestUUID(t), "report.pdf", "application/pdf", f)

	req := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), bytes.NewReader(content))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Chunk-Sha256", sha)
	rec := env.do(req)
	assertAPIError(t, rec, http.StatusUnsupportedMediaType, "unsupported_media_type")
	env.assertNoLeak(rec, token)
	if strings.Contains(rec.Body.String(), "AAAA") {
		t.Fatalf("error response leaked uploaded content: %s", rec.Body.String())
	}

	// The rejected chunk must not advance the session.
	getRec := env.do(env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+session.UploadSessionID, token, "", nil))
	if getRec.Code != http.StatusOK {
		t.Fatalf("GET session status = %d; body=%s", getRec.Code, getRec.Body.String())
	}
	var got filetransfer.UploadSession
	decodeStrictJSON(t, getRec.Body.Bytes(), &got)
	if got.Status != filetransfer.StatusActive || got.UploadedBytes != 0 || len(got.ReceivedChunkIndexes) != 0 {
		t.Fatalf("session after rejected chunk = %+v", got)
	}

	// A valid PDF chunk on the same session is accepted and can complete.
	res := env.mustPutChunk(token, session.UploadSessionID, 0, valid, validSHA)
	if res.ChunkIndex != 0 || res.ChunkSizeBytes != testChunkSize || res.UploadedBytes != testChunkSize {
		t.Fatalf("valid chunk result = %+v", res)
	}
	completeRec := env.do(env.jsonRequest(
		http.MethodPost,
		"/v1/host/uploads/"+session.UploadSessionID+"/complete",
		token,
		newTestUUID(t),
		completeBody("report.pdf", "application/pdf", testChunkSize, validSHA),
	))
	if completeRec.Code != http.StatusOK {
		t.Fatalf("complete status = %d; body=%s", completeRec.Code, completeRec.Body.String())
	}
	var done filetransfer.UploadCompleteResult
	decodeStrictJSON(t, completeRec.Body.Bytes(), &done)
	if done.SizeBytes != testChunkSize || done.SHA256Hex != validSHA || done.MimeType != "application/pdf" {
		t.Fatalf("complete result = %+v", done)
	}
}

func TestZeroByteBinaryUploadRejectedAtCompletion(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	empty := newTestFile(0, testChunkSize)

	pdfSession := env.mustCreate(token, newTestUUID(t), "report.pdf", "application/pdf", empty)
	rec := env.do(env.jsonRequest(
		http.MethodPost,
		"/v1/host/uploads/"+pdfSession.UploadSessionID+"/complete",
		token,
		newTestUUID(t),
		completeBody("report.pdf", "application/pdf", 0, empty.sha256Hex),
	))
	assertAPIError(t, rec, http.StatusUnsupportedMediaType, "unsupported_media_type")
	env.assertNoLeak(rec, token)

	getRec := env.do(env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+pdfSession.UploadSessionID, token, "", nil))
	if getRec.Code != http.StatusOK {
		t.Fatalf("GET session status = %d; body=%s", getRec.Code, getRec.Body.String())
	}
	var got filetransfer.UploadSession
	decodeStrictJSON(t, getRec.Body.Bytes(), &got)
	if got.Status != filetransfer.StatusActive || got.UploadedBytes != 0 {
		t.Fatalf("session after rejected completion = %+v", got)
	}

	// Empty text/plain remains a valid attachment.
	textSession := env.mustCreate(token, newTestUUID(t), "note.txt", "text/plain", empty)
	textRec := env.do(env.jsonRequest(
		http.MethodPost,
		"/v1/host/uploads/"+textSession.UploadSessionID+"/complete",
		token,
		newTestUUID(t),
		completeBody("note.txt", "text/plain", 0, empty.sha256Hex),
	))
	if textRec.Code != http.StatusOK {
		t.Fatalf("zero-byte text complete status = %d; body=%s", textRec.Code, textRec.Body.String())
	}
	var done filetransfer.UploadCompleteResult
	decodeStrictJSON(t, textRec.Body.Bytes(), &done)
	if done.SizeBytes != 0 || done.MimeType != "text/plain" {
		t.Fatalf("zero-byte text result = %+v", done)
	}
}
