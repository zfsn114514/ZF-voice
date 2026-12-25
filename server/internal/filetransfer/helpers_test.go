package filetransfer

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"sync"
	"testing"
	"time"
)

const (
	testServerID   = "019a0000-0000-7000-8000-000000000001"
	testChannelID  = "019a0000-0000-7000-8000-000000000002"
	testUploaderID = "019a0000-0000-7000-8000-000000000003"
)

type fakeClock struct {
	mu sync.Mutex
	t  time.Time
}

func newFakeClock() *fakeClock {
	return &fakeClock{t: time.Date(2026, 12, 25, 10, 0, 0, 0, time.UTC)}
}

func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *fakeClock) Advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

func (c *fakeClock) Set(t time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = t
}

func newTestUUID(t *testing.T) string {
	t.Helper()
	id, err := newUUIDv7(time.Now())
	if err != nil {
		t.Fatalf("newUUIDv7: %v", err)
	}
	return id
}

// newTestEngine builds an engine rooted in t.TempDir() (or at root when
// non-empty, to simulate reopening the same store).
func newTestEngine(t *testing.T, root string, clock *fakeClock, mutate func(cfg *Config)) *Engine {
	t.Helper()
	if clock == nil {
		clock = newFakeClock()
	}
	if root == "" {
		root = t.TempDir()
	}
	cfg := Config{RootDir: root, Clock: clock.Now}
	if mutate != nil {
		mutate(&cfg)
	}
	e, err := NewEngine(cfg)
	if err != nil {
		t.Fatalf("NewEngine: %v", err)
	}
	return e
}

// testPDFPrefix makes deterministic pattern payloads carry a valid PDF file
// signature at offset 0, so default binary signature enforcement accepts the
// application/pdf fixtures used across these tests.
const testPDFPrefix = "%PDF-1.4\n"

// patternBytesWithPDFSignature returns deterministic chunk content with a
// valid PDF signature at offset 0, matching the default binary signature
// enforcement for application/pdf sessions.
func patternBytesWithPDFSignature(chunkIndex int, size int64) []byte {
	b := make([]byte, size)
	for i := range b {
		b[i] = byte((uint64(chunkIndex)*131 + uint64(i)*17 + 29) % 251)
	}
	copy(b, testPDFPrefix)
	return b
}

func sha256HexOfBytes(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// patternByte produces deterministic content for (chunkIndex, offset).
func patternByte(chunkIndex int, offset int64) byte {
	if chunkIndex == 0 && offset < int64(len(testPDFPrefix)) {
		return testPDFPrefix[offset]
	}
	return byte((uint64(chunkIndex)*131 + uint64(offset)*17 + 29) % 251)
}

// patternReader streams deterministic chunk content without buffering it,
// optionally failing after failAfter bytes with injectErr.
type patternReader struct {
	chunkIndex int
	size       int64
	pos        int64
	failAfter  int64
	injectErr  error
	maxReadLen int
}

func newPatternReader(chunkIndex int, size int64) *patternReader {
	return &patternReader{chunkIndex: chunkIndex, size: size, failAfter: -1}
}

func newFailingPatternReader(chunkIndex int, size, failAfter int64) *patternReader {
	return &patternReader{chunkIndex: chunkIndex, size: size, failAfter: failAfter, injectErr: errors.New("simulated source read failure")}
}

func (r *patternReader) Read(p []byte) (int, error) {
	if len(p) > r.maxReadLen {
		r.maxReadLen = len(p)
	}
	if r.failAfter >= 0 && r.pos >= r.failAfter {
		return 0, r.injectErr
	}
	if r.pos >= r.size {
		return 0, io.EOF
	}
	limit := r.size
	if r.failAfter >= 0 && r.failAfter < limit {
		limit = r.failAfter
	}
	remaining := limit - r.pos
	n := int64(len(p))
	if n > remaining {
		n = remaining
	}
	for i := int64(0); i < n; i++ {
		p[i] = patternByte(r.chunkIndex, r.pos+i)
	}
	r.pos += n
	return int(n), nil
}

func patternChunkSHA256(chunkIndex int, size int64) string {
	h := sha256.New()
	buf := make([]byte, copyBufSize)
	r := newPatternReader(chunkIndex, size)
	for {
		n, err := r.Read(buf)
		if n > 0 {
			_, _ = h.Write(buf[:n])
		}
		if err == io.EOF {
			break
		}
	}
	return hex.EncodeToString(h.Sum(nil))
}

// patternFileSHA256 computes the expected full-file digest of the concatenated
// chunks produced by patternReader for the given total and chunk size.
func patternFileSHA256(total, chunkSize int64) string {
	h := sha256.New()
	buf := make([]byte, copyBufSize)
	var offset int64
	for index := 0; offset < total; index++ {
		size := chunkSize
		if total-offset < size {
			size = total - offset
		}
		r := newPatternReader(index, size)
		for {
			n, err := r.Read(buf)
			if n > 0 {
				_, _ = h.Write(buf[:n])
			}
			if err == io.EOF {
				break
			}
		}
		offset += size
	}
	return hex.EncodeToString(h.Sum(nil))
}

func expectedChunkSize(total, chunkSize int64, index int) int64 {
	offset := int64(index) * chunkSize
	if offset >= total {
		return 0
	}
	remain := total - offset
	if remain > chunkSize {
		remain = chunkSize
	}
	return remain
}

func int64Ptr(v int64) *int64 { return &v }

// defaultCreateRequest returns a valid request with unknown total/sha unless
// overridden by the caller.
func defaultCreateRequest() CreateRequest {
	req := CreateRequest{
		ServerID:   testServerID,
		ChannelID:  testChannelID,
		UploaderID: testUploaderID,
		Filename:   "report.pdf",
		MimeType:   "application/pdf",
		ChunkSize:  MinChunkSize,
	}
	return req
}

func writeChunkPattern(e *Engine, sessionID string, index int, size int64) (UploadChunkResult, error) {
	return e.WriteChunk(context.Background(), sessionID, index, patternChunkSHA256(index, size), newPatternReader(index, size))
}

// uploadAllChunks writes every chunk for a file of total bytes and returns the
// expected full-file SHA-256.
func uploadAllChunks(t *testing.T, e *Engine, sessionID string, total, chunkSize int64) string {
	t.Helper()
	for index := 0; ; index++ {
		size := expectedChunkSize(total, chunkSize, index)
		if size == 0 {
			break
		}
		if _, err := writeChunkPattern(e, sessionID, index, size); err != nil {
			t.Fatalf("write chunk %d: %v", index, err)
		}
	}
	return patternFileSHA256(total, chunkSize)
}

func createSessionOK(t *testing.T, e *Engine, req CreateRequest) UploadSession {
	t.Helper()
	session, err := e.CreateSession(context.Background(), req)
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	return session
}

func completeOK(t *testing.T, e *Engine, sessionID string, req CompleteRequest) UploadCompleteResult {
	t.Helper()
	res, err := e.Complete(context.Background(), sessionID, req)
	if err != nil {
		t.Fatalf("Complete: %v", err)
	}
	return res
}

func requireCode(t *testing.T, err error, wantCode string) {
	t.Helper()
	if err == nil {
		t.Fatalf("expected error with code %q, got nil", wantCode)
	}
	if got := CodeOf(err); got != wantCode {
		t.Fatalf("expected error code %q, got %q (%v)", wantCode, got, err)
	}
}

func requireSentinel(t *testing.T, err, sentinel error, label string) {
	t.Helper()
	if !errors.Is(err, sentinel) {
		t.Fatalf("%s: expected errors.Is(err, %v), got %v", label, sentinel, err)
	}
}
