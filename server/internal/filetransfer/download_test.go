package filetransfer

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"testing"
)

// patternByteAt returns the expected content byte at a global file offset.
func patternByteAt(offset, chunkSize int64) byte {
	return patternByte(int(offset/chunkSize), offset%chunkSize)
}

// uploadPatternFile creates, uploads and completes a file, returning the
// attachment id and its expected digest.
func uploadPatternFile(t *testing.T, e *Engine, total, chunkSize int64, filename, mimeType string) (string, string) {
	t.Helper()
	req := defaultCreateRequest()
	req.Filename = filename
	req.MimeType = mimeType
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)
	expectedSHA := uploadAllChunks(t, e, session.UploadSessionID, total, chunkSize)
	result := completeOK(t, e, session.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: expectedSHA})
	return result.AttachmentID, expectedSHA
}

func readAllDownload(t *testing.T, dl *Download) []byte {
	t.Helper()
	if dl.Body == nil {
		t.Fatal("download body is nil")
	}
	data, err := io.ReadAll(dl.Body)
	if err != nil {
		t.Fatalf("read download body: %v", err)
	}
	return data
}

func TestOpenDownloadFullAndHeaders(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	total := int64(chunkSize + 7)
	ctx := context.Background()
	attachmentID, expectedSHA := uploadPatternFile(t, e, total, chunkSize, "报告 2026.pdf", "application/pdf")

	dl, err := e.OpenDownload(ctx, attachmentID, "")
	if err != nil {
		t.Fatalf("OpenDownload: %v", err)
	}
	defer dl.Close()

	if dl.Status != http.StatusOK {
		t.Fatalf("status = %d, want 200", dl.Status)
	}
	if dl.Offset != 0 || dl.Length != total || dl.ContentLength != total || dl.ContentRange != "" {
		t.Fatalf("download window = offset %d length %d contentLength %d contentRange %q", dl.Offset, dl.Length, dl.ContentLength, dl.ContentRange)
	}
	if dl.ContentType != "application/pdf" || dl.AcceptRanges != "bytes" || dl.ETag != `"`+expectedSHA+`"` {
		t.Fatalf("download headers = content-type %q accept-ranges %q etag %q", dl.ContentType, dl.AcceptRanges, dl.ETag)
	}
	wantDisposition := `attachment; filename="__ 2026.pdf"; filename*=UTF-8''%E6%8A%A5%E5%91%8A%202026.pdf`
	if dl.ContentDisposition != wantDisposition {
		t.Fatalf("Content-Disposition = %q, want %q", dl.ContentDisposition, wantDisposition)
	}
	if dl.Attachment.AttachmentID != attachmentID || dl.Attachment.Filename != "报告 2026.pdf" || dl.Attachment.MimeType != "application/pdf" || dl.Attachment.SizeBytes != total || dl.Attachment.SHA256Hex != expectedSHA || dl.Attachment.UploaderID != testUploaderID || dl.Attachment.DeletedAt != nil {
		t.Fatalf("download attachment metadata = %+v", dl.Attachment)
	}
	encoded, _ := json.Marshal(dl.Attachment)
	if bytes.Contains(encoded, []byte("storageKey")) || bytes.Contains(encoded, []byte("objects/")) {
		t.Fatalf("download metadata leaks storage key: %s", encoded)
	}

	hdr := http.Header{}
	hdr.Set("Content-Range", "stale")
	dl.ApplyHeaders(hdr)
	if hdr.Get("Content-Type") != "application/pdf" || hdr.Get("Content-Length") != strconv.FormatInt(total, 10) || hdr.Get("Content-Disposition") != wantDisposition || hdr.Get("Accept-Ranges") != "bytes" || hdr.Get("ETag") != `"`+expectedSHA+`"` {
		t.Fatalf("applied headers = %v", hdr)
	}
	if got := hdr.Get("Content-Range"); got != "" {
		t.Fatalf("full response must not carry Content-Range, got %q", got)
	}

	body := readAllDownload(t, dl)
	if int64(len(body)) != total {
		t.Fatalf("body length = %d, want %d", len(body), total)
	}
	sum := sha256.Sum256(body)
	if hex.EncodeToString(sum[:]) != expectedSHA {
		t.Fatalf("body digest mismatch")
	}
	if body[0] != patternByteAt(0, chunkSize) || body[len(body)-1] != patternByteAt(total-1, chunkSize) {
		t.Fatalf("body boundary bytes mismatch")
	}
	if err := dl.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
}

func TestOpenDownloadSingleRange(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	total := int64(chunkSize + 7)
	ctx := context.Background()
	attachmentID, expectedSHA := uploadPatternFile(t, e, total, chunkSize, "report.pdf", "application/pdf")

	cases := []struct {
		header     string
		wantStatus int
		wantStart  int64
		wantEnd    int64
	}{
		{"bytes=0-0", 206, 0, 0},
		{"bytes=10-19", 206, 10, 19},
		{fmt.Sprintf("bytes=%d-", chunkSize-1), 206, chunkSize - 1, total - 1},
		{"bytes=-2", 206, total - 2, total - 1},
		{"bytes=-99999999", 206, 0, total - 1},
		{fmt.Sprintf("bytes=0-%d", total+50), 206, 0, total - 1},
		{fmt.Sprintf("bytes=%d-%d", total-3, total-1), 206, total - 3, total - 1},
	}
	for _, tc := range cases {
		dl, err := e.OpenDownload(ctx, attachmentID, tc.header)
		if err != nil {
			t.Fatalf("OpenDownload(%q): %v", tc.header, err)
		}
		wantLength := tc.wantEnd - tc.wantStart + 1
		if dl.Status != tc.wantStatus || dl.Offset != tc.wantStart || dl.Length != wantLength || dl.ContentLength != wantLength {
			t.Fatalf("OpenDownload(%q) window = status %d offset %d length %d contentLength %d", tc.header, dl.Status, dl.Offset, dl.Length, dl.ContentLength)
		}
		wantRange := fmt.Sprintf("bytes %d-%d/%d", tc.wantStart, tc.wantEnd, total)
		if dl.ContentRange != wantRange {
			t.Fatalf("OpenDownload(%q) Content-Range = %q, want %q", tc.header, dl.ContentRange, wantRange)
		}
		hdr := http.Header{}
		dl.ApplyHeaders(hdr)
		if hdr.Get("Content-Range") != wantRange || hdr.Get("Content-Length") != strconv.FormatInt(wantLength, 10) || hdr.Get("Accept-Ranges") != "bytes" || hdr.Get("ETag") != `"`+expectedSHA+`"` {
			t.Fatalf("OpenDownload(%q) headers = %v", tc.header, hdr)
		}
		body := readAllDownload(t, dl)
		if int64(len(body)) != wantLength {
			t.Fatalf("OpenDownload(%q) body length = %d, want %d", tc.header, len(body), wantLength)
		}
		for i, b := range body {
			if want := patternByteAt(tc.wantStart+int64(i), chunkSize); b != want {
				t.Fatalf("OpenDownload(%q) body byte %d = %d, want %d", tc.header, i, b, want)
			}
		}
		if err := dl.Close(); err != nil {
			t.Fatalf("Close: %v", err)
		}
	}
}

func TestOpenDownloadRejectsInvalidRanges(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	total := int64(chunkSize + 7)
	ctx := context.Background()
	attachmentID, _ := uploadPatternFile(t, e, total, chunkSize, "report.pdf", "application/pdf")

	bad := []string{
		fmt.Sprintf("bytes=%d-", total),
		fmt.Sprintf("bytes=%d-%d", total+10, total+20),
		"bytes=5-4",
		"bytes=-0",
		"bytes=",
		"bytes=0-1,4-5",
		"bytes=0-1, 4-5",
		"items=0-1",
		"bytes=abc-def",
		"bytes=0",
	}
	for _, header := range bad {
		dl, err := e.OpenDownload(ctx, attachmentID, header)
		if err == nil || dl != nil {
			t.Fatalf("OpenDownload(%q) = (%v, %v), want 416 error", header, dl, err)
		}
		requireCode(t, err, CodeRangeNotSatisfiable)
		if !strings.Contains(err.Error(), "range_not_satisfiable") {
			t.Fatalf("error string = %q", err.Error())
		}
	}
	// The attachment remains fully downloadable after rejected ranges.
	dl, err := e.OpenDownload(ctx, attachmentID, "")
	if err != nil {
		t.Fatalf("full download after invalid ranges: %v", err)
	}
	_ = dl.Close()
}

func TestZeroByteDownload(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	ctx := context.Background()
	attachmentID, _ := uploadPatternFile(t, e, 0, MinChunkSize, "empty.txt", "text/plain")

	dl, err := e.OpenDownload(ctx, attachmentID, "")
	if err != nil {
		t.Fatalf("OpenDownload: %v", err)
	}
	if dl.Status != http.StatusOK || dl.Length != 0 || dl.ContentLength != 0 || dl.ContentRange != "" || dl.ETag != `"`+emptyFileSHA256+`"` {
		t.Fatalf("zero-byte download = %+v", dl)
	}
	hdr := http.Header{}
	dl.ApplyHeaders(hdr)
	if hdr.Get("Content-Length") != "0" || hdr.Get("Content-Type") != "text/plain" {
		t.Fatalf("zero-byte headers = %v", hdr)
	}
	body := readAllDownload(t, dl)
	if len(body) != 0 {
		t.Fatalf("zero-byte body length = %d", len(body))
	}
	_ = dl.Close()

	for _, header := range []string{"bytes=0-0", "bytes=0-", "bytes=-1"} {
		_, err := e.OpenDownload(ctx, attachmentID, header)
		requireCode(t, err, CodeRangeNotSatisfiable)
	}
}

func TestDeleteAttachmentAndNotFoundPaths(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	e := newTestEngine(t, root, clock, nil)
	ctx := context.Background()
	const chunkSize = MinChunkSize
	attachmentID, _ := uploadPatternFile(t, e, chunkSize, chunkSize, "report.pdf", "application/pdf")

	if dl, err := e.OpenDownload(ctx, attachmentID, ""); err != nil {
		t.Fatalf("OpenDownload before delete: %v", err)
	} else if err := dl.Close(); err != nil {
		t.Fatalf("Close before delete: %v", err)
	}
	if err := e.DeleteAttachment(ctx, attachmentID); err != nil {
		t.Fatalf("DeleteAttachment: %v", err)
	}
	if _, err := os.Stat(e.objectPath(attachmentID)); !os.IsNotExist(err) {
		t.Fatalf("object file survived delete: %v", err)
	}
	_, err := e.OpenDownload(ctx, attachmentID, "")
	requireCode(t, err, CodeNotFound)
	requireCode(t, e.DeleteAttachment(ctx, attachmentID), CodeNotFound)
	ah := e.attachmentHandleFor(attachmentID)
	if ah == nil || ah.record.DeletedAt == nil || *ah.record.DeletedAt != "2026-12-25T10:00:00.000Z" {
		t.Fatalf("deleted metadata record = %+v", ah)
	}
	if ah.record.public().DeletedAt == nil {
		t.Fatal("public attachment missing deletedAt after delete")
	}
	// Deleted state and metadata persist across reopen.
	e2 := newTestEngine(t, root, clock, nil)
	if _, err := e2.OpenDownload(ctx, attachmentID, ""); CodeOf(err) != CodeNotFound {
		t.Fatalf("download after reopen+delete code = %q", CodeOf(err))
	}
	requireCode(t, e2.DeleteAttachment(ctx, attachmentID), CodeNotFound)

	// Unknown and malformed attachment ids.
	_, err = e.OpenDownload(ctx, newTestUUID(t), "")
	requireCode(t, err, CodeNotFound)
	_, err = e.OpenDownload(ctx, "not-a-uuid", "")
	requireCode(t, err, CodeNotFound)
	requireCode(t, e.DeleteAttachment(ctx, newTestUUID(t)), CodeNotFound)
	requireCode(t, e.DeleteAttachment(ctx, "not-a-uuid"), CodeNotFound)
}

func TestOpenDownloadDetectsInconsistentObject(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	ctx := context.Background()
	const chunkSize = MinChunkSize

	// Missing object behind existing metadata reports not_found.
	missingID, _ := uploadPatternFile(t, e, 0, chunkSize, "a.txt", "text/plain")
	if err := os.Remove(e.objectPath(missingID)); err != nil {
		t.Fatalf("remove object: %v", err)
	}
	_, err := e.OpenDownload(ctx, missingID, "")
	requireCode(t, err, CodeNotFound)

	// Size mismatch between object and metadata is an internal consistency error.
	mismatchID, _ := uploadPatternFile(t, e, 16, chunkSize, "b.txt", "text/plain")
	f, err := os.OpenFile(e.objectPath(mismatchID), os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		t.Fatalf("open object: %v", err)
	}
	if _, err := f.Write([]byte("extra")); err != nil {
		t.Fatalf("append object: %v", err)
	}
	_ = f.Close()
	_, err = e.OpenDownload(ctx, mismatchID, "")
	requireCode(t, err, CodeInternalError)
}
