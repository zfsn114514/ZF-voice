package filetransfer

import (
	"bytes"
	"context"
	"errors"
	"os"
	"strings"
	"testing"
)

func TestDefaultContentValidatorAcceptsWhitelistedSignatures(t *testing.T) {
	valid := []struct {
		mimeType string
		prefix   []byte
	}{
		{"image/jpeg", []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10}},
		{"image/png", []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00}},
		{"image/webp", append([]byte("RIFF"), append([]byte{0x24, 0x00, 0x00, 0x00}, []byte("WEBPVP8 ")...)...)},
		{"image/gif", []byte("GIF87a\x01\x00")},
		{"image/gif", []byte("GIF89a\x01\x00")},
		{"application/pdf", []byte("%PDF-1.7\n")},
		{"application/zip", []byte{'P', 'K', 0x03, 0x04, 0x14, 0x00}},
		{"application/zip", []byte{'P', 'K', 0x05, 0x06, 0x00, 0x00}},
		{"application/zip", []byte{'P', 'K', 0x07, 0x08, 0x00, 0x00}},
		{"application/vnd.openxmlformats-officedocument.wordprocessingml.document", []byte{'P', 'K', 0x03, 0x04, 0x14, 0x00}},
		{"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", []byte{'P', 'K', 0x03, 0x04, 0x14, 0x00}},
		{"application/vnd.openxmlformats-officedocument.presentationml.presentation", []byte{'P', 'K', 0x03, 0x04, 0x14, 0x00}},
		{"application/msword", []byte{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0x00, 0x00}},
		{"application/vnd.ms-excel", []byte{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0x00, 0x00}},
		{"application/vnd.ms-powerpoint", []byte{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0x00, 0x00}},
		{"audio/mpeg", []byte("ID3\x04\x00\x00\x00")},
		{"audio/mpeg", []byte{0xFF, 0xFB, 0x90, 0x64}},
		{"audio/mpeg", []byte{0xFF, 0xF3, 0x80, 0x00}},
		{"video/mp4", []byte{0x00, 0x00, 0x00, 0x18, 'f', 't', 'y', 'p', 'i', 's', 'o', 'm'}},
		{"video/mp4", []byte{0x00, 0x00, 0x00, 0x01, 'f', 't', 'y', 'p', 'i', 's', 'o', 'm'}},
		{"text/plain", nil},
		{"text/plain", []byte{0xFF, 0xD8, 0xFF}},
		{"application/x-custom", []byte("anything")},
	}
	for _, tc := range valid {
		if err := DefaultContentValidator(tc.mimeType, tc.prefix); err != nil {
			t.Errorf("DefaultContentValidator(%q, %x) = %v, want nil", tc.mimeType, tc.prefix, err)
		}
	}
}

func TestDefaultContentValidatorRejectsMismatchedOrShortSignatures(t *testing.T) {
	invalid := []struct {
		name     string
		mimeType string
		prefix   []byte
	}{
		{"jpeg empty", "image/jpeg", nil},
		{"jpeg wrong", "image/jpeg", []byte{0xFF, 0xD8, 0x00}},
		{"jpeg truncated", "image/jpeg", []byte{0xFF, 0xD8}},
		{"jpeg png bytes", "image/jpeg", []byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}},
		{"png short", "image/png", []byte{0x89, 'P', 'N', 'G'}},
		{"webp missing webp", "image/webp", []byte("RIFF\x24\x00\x00\x00AVI ")},
		{"webp truncated", "image/webp", []byte("RIFF\x24\x00\x00\x00WEB")},
		{"gif wrong version", "image/gif", []byte("GIF88a")},
		{"pdf missing dash", "application/pdf", []byte("%PDF")},
		{"pdf leading whitespace", "application/pdf", []byte(" %PDF-1.7")},
		{"zip wrong magic", "application/zip", []byte{'P', 'K', 0x00, 0x00}},
		{"docx empty archive marker", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", []byte{'P', 'K', 0x05, 0x06, 0x00, 0x00}},
		{"xlsx plain bytes", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", []byte("not a zip")},
		{"pptx spanned marker", "application/vnd.openxmlformats-officedocument.presentationml.presentation", []byte{'P', 'K', 0x07, 0x08}},
		{"doc ole truncated", "application/msword", []byte{0xD0, 0xCF, 0x11, 0xE0}},
		{"xls wrong ole", "application/vnd.ms-excel", []byte{0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE0}},
		{"ppt random", "application/vnd.ms-powerpoint", []byte("PK\x03\x04")},
		{"mp3 empty", "audio/mpeg", nil},
		{"mp3 reserved version bits", "audio/mpeg", []byte{0xFF, 0xE8, 0x90}},
		{"mp3 reserved layer bits", "audio/mpeg", []byte{0xFF, 0xE1, 0x90}},
		{"mp3 wrong sync", "audio/mpeg", []byte{0xFE, 0xFB, 0x90}},
		{"mp4 missing ftyp", "video/mp4", []byte{0x00, 0x00, 0x00, 0x18, 'm', 'o', 'o', 'v'}},
		{"mp4 truncated", "video/mp4", []byte{0x00, 0x00, 0x00, 0x18, 'f', 't', 'y'}},
		{"mp4 zero box size", "video/mp4", []byte{0x00, 0x00, 0x00, 0x00, 'f', 't', 'y', 'p'}},
		{"mp4 small box size", "video/mp4", []byte{0x00, 0x00, 0x00, 0x07, 'f', 't', 'y', 'p'}},
	}
	for _, tc := range invalid {
		err := DefaultContentValidator(tc.mimeType, tc.prefix)
		if err == nil {
			t.Errorf("%s: DefaultContentValidator(%q, %x) = nil, want rejection", tc.name, tc.mimeType, tc.prefix)
			continue
		}
		if !strings.Contains(err.Error(), tc.mimeType) {
			t.Errorf("%s: error %q should name the mime type", tc.name, err)
		}
	}
}

func TestDefaultContentValidatorInspectsOnlyProbePrefix(t *testing.T) {
	// A signature beyond maxSignatureProbeBytes is not examined; only the
	// leading probe bytes determine acceptance.
	prefix := make([]byte, maxSignatureProbeBytes)
	copy(prefix, "%PDF-")
	if err := DefaultContentValidator("application/pdf", prefix); err != nil {
		t.Fatalf("valid probe rejected: %v", err)
	}
	long := append(append([]byte{}, []byte("%PDF-1.7\n")...), bytes.Repeat([]byte{'x'}, 128)...)
	if err := DefaultContentValidator("application/pdf", long); err != nil {
		t.Fatalf("long valid prefix rejected: %v", err)
	}
}

func writeRawChunk(t *testing.T, e *Engine, sessionID string, index int, content []byte) (UploadChunkResult, error) {
	t.Helper()
	return e.WriteChunk(context.Background(), sessionID, index, sha256HexOfBytes(content), bytes.NewReader(content))
}

func TestWriteChunkRejectsInvalidBinarySignature(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	ctx := context.Background()
	const chunkSize = MinChunkSize

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(chunkSize)
	session := createSessionOK(t, e, req)

	invalid := bytes.Repeat([]byte("A"), int(chunkSize))
	_, err := writeRawChunk(t, e, session.UploadSessionID, 0, invalid)
	requireCode(t, err, CodeUnsupportedMediaType)
	if strings.Contains(err.Error(), "AAAA") {
		t.Fatalf("error leaked content bytes: %v", err)
	}
	snap, err := e.GetSession(ctx, session.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession after rejection: %v", err)
	}
	if snap.Status != StatusActive || snap.UploadedBytes != 0 || len(snap.ReceivedChunkIndexes) != 0 {
		t.Fatalf("rejected chunk mutated session: %+v", snap)
	}
	entries, err := os.ReadDir(e.chunksDir(session.UploadSessionID))
	if err != nil {
		t.Fatalf("read chunks dir: %v", err)
	}
	if len(entries) != 0 {
		t.Fatalf("rejected chunk left files behind: %v", entries)
	}

	// Replacing chunk 0 with valid PDF content succeeds on the same session.
	valid := patternBytesWithPDFSignature(0, chunkSize)
	if _, err := writeRawChunk(t, e, session.UploadSessionID, 0, valid); err != nil {
		t.Fatalf("valid chunk 0 rejected: %v", err)
	}
	if _, err := e.Complete(ctx, session.UploadSessionID, CompleteRequest{
		TotalBytes: int64Ptr(chunkSize),
		SHA256Hex:  sha256HexOfBytes(valid),
	}); err != nil {
		t.Fatalf("Complete after valid chunk: %v", err)
	}
}

func TestWriteChunkSignatureOnlyCheckedForChunkZero(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	ctx := context.Background()
	const chunkSize = MinChunkSize
	const total = 2 * chunkSize

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)

	// Chunk 1 contains arbitrary bytes after the signature window and is
	// accepted even though its content does not start with a PDF header.
	chunk1 := bytes.Repeat([]byte{0x5A}, int(chunkSize))
	if _, err := writeRawChunk(t, e, session.UploadSessionID, 1, chunk1); err != nil {
		t.Fatalf("chunk 1 rejected: %v", err)
	}
	_, err := writeRawChunk(t, e, session.UploadSessionID, 0, bytes.Repeat([]byte{0x41}, int(chunkSize)))
	requireCode(t, err, CodeUnsupportedMediaType)

	valid0 := patternBytesWithPDFSignature(0, chunkSize)
	if _, err := writeRawChunk(t, e, session.UploadSessionID, 0, valid0); err != nil {
		t.Fatalf("valid chunk 0 rejected: %v", err)
	}
	full := append(append([]byte{}, valid0...), chunk1...)
	if _, err := e.Complete(ctx, session.UploadSessionID, CompleteRequest{
		TotalBytes: int64Ptr(total),
		SHA256Hex:  sha256HexOfBytes(full),
	}); err != nil {
		t.Fatalf("Complete: %v", err)
	}
}

func TestShortAndEmptyBinaryUploadsRejected(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	ctx := context.Background()

	// A file shorter than the PDF signature cannot be valid.
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(3)
	short := createSessionOK(t, e, req)
	_, err := writeRawChunk(t, e, short.UploadSessionID, 0, []byte("%PD"))
	requireCode(t, err, CodeUnsupportedMediaType)
	snap, err := e.GetSession(ctx, short.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if snap.UploadedBytes != 0 || len(snap.ReceivedChunkIndexes) != 0 {
		t.Fatalf("short upload mutated session: %+v", snap)
	}

	// A zero-byte upload of a binary MIME type is rejected at completion.
	empty := defaultCreateRequest()
	empty.TotalBytes = int64Ptr(0)
	emptySession := createSessionOK(t, e, empty)
	_, err = e.Complete(ctx, emptySession.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})
	requireCode(t, err, CodeUnsupportedMediaType)
	snap, err = e.GetSession(ctx, emptySession.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession after empty rejection: %v", err)
	}
	if snap.Status != StatusActive || snap.UploadedBytes != 0 {
		t.Fatalf("empty rejection mutated session: %+v", snap)
	}
	if len(e.attachments) != 0 {
		t.Fatalf("empty binary upload created attachments: %d", len(e.attachments))
	}

	// The same zero-byte upload as text/plain remains valid.
	textReq := defaultCreateRequest()
	textReq.Filename = "empty.txt"
	textReq.MimeType = "text/plain"
	textReq.TotalBytes = int64Ptr(0)
	textSession := createSessionOK(t, e, textReq)
	done := completeOK(t, e, textSession.UploadSessionID, CompleteRequest{TotalBytes: int64Ptr(0), SHA256Hex: emptyFileSHA256})
	if done.SizeBytes != 0 {
		t.Fatalf("zero-byte text result = %+v", done)
	}
}

func TestCompleteRevalidatesLegacySessionAfterRestart(t *testing.T) {
	root := t.TempDir()
	clock := newFakeClock()
	ctx := context.Background()
	const chunkSize = MinChunkSize

	early := newTestEngine(t, root, clock, func(cfg *Config) {
		// Simulate a session created before signature enforcement existed.
		cfg.Content = func(string, []byte) error { return nil }
	})
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(chunkSize)
	session := createSessionOK(t, early, req)
	invalid := bytes.Repeat([]byte("BAD!"), int(chunkSize/4))
	if _, err := writeRawChunk(t, early, session.UploadSessionID, 0, invalid); err != nil {
		t.Fatalf("seed chunk 0: %v", err)
	}

	strict := newTestEngine(t, root, clock, nil)
	_, err := strict.Complete(ctx, session.UploadSessionID, CompleteRequest{
		TotalBytes: int64Ptr(chunkSize),
		SHA256Hex:  sha256HexOfBytes(invalid),
	})
	requireCode(t, err, CodeUnsupportedMediaType)
	snap, err := strict.GetSession(ctx, session.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if snap.Status != StatusActive || snap.UploadedBytes != chunkSize {
		t.Fatalf("rejected completion mutated session: %+v", snap)
	}
	if len(strict.attachments) != 0 {
		t.Fatalf("rejected completion committed attachments: %d", len(strict.attachments))
	}
	if err := strict.Abort(ctx, session.UploadSessionID); err != nil {
		t.Fatalf("Abort after rejected completion: %v", err)
	}
}

func TestCustomContentValidatorInjected(t *testing.T) {
	var calls []string
	var prefixes [][]byte
	allow := false
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, func(cfg *Config) {
		cfg.Content = func(mimeType string, prefix []byte) error {
			calls = append(calls, mimeType)
			prefixes = append(prefixes, append([]byte(nil), prefix...))
			if allow {
				return nil
			}
			return errors.New("custom rejection")
		}
	})
	ctx := context.Background()
	const total = 64

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)
	content := bytes.Repeat([]byte{'a'}, total)

	_, err := writeRawChunk(t, e, session.UploadSessionID, 0, content)
	requireCode(t, err, CodeUnsupportedMediaType)
	if len(calls) != 1 || calls[0] != "application/pdf" {
		t.Fatalf("content validator calls = %v", calls)
	}
	if len(prefixes[0]) != maxSignatureProbeBytes {
		t.Fatalf("prefix length = %d, want %d", len(prefixes[0]), maxSignatureProbeBytes)
	}
	if string(prefixes[0]) != strings.Repeat("a", maxSignatureProbeBytes) {
		t.Fatalf("prefix = %q", prefixes[0])
	}

	// Allowing the validator permits the chunk and completion re-invokes it.
	allow = true
	if _, err := writeRawChunk(t, e, session.UploadSessionID, 0, content); err != nil {
		t.Fatalf("allowed chunk rejected: %v", err)
	}
	if len(calls) != 2 {
		t.Fatalf("validator calls after chunk = %d, want 2", len(calls))
	}
	if _, err := e.Complete(ctx, session.UploadSessionID, CompleteRequest{
		TotalBytes: int64Ptr(total),
		SHA256Hex:  sha256HexOfBytes(content),
	}); err != nil {
		t.Fatalf("Complete with allowed content: %v", err)
	}
	if len(calls) != 3 || calls[2] != "application/pdf" {
		t.Fatalf("validator calls after complete = %v", calls)
	}
	if len(prefixes[2]) != maxSignatureProbeBytes || string(prefixes[2]) != strings.Repeat("a", maxSignatureProbeBytes) {
		t.Fatalf("completion prefix = %q (len %d)", prefixes[2], len(prefixes[2]))
	}
}
