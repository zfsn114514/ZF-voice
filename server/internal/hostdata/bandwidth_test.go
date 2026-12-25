package hostdata

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"sync"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

const testBandwidthRate = 256 * 1024 // bytes per second; burst equals one second

// waitRecorder records every bandwidth sleep and advances the fake clock so
// token-bucket waits are deterministic and instantaneous.
type waitRecorder struct {
	mu    sync.Mutex
	waits []time.Duration
}

func (w *waitRecorder) count() int {
	w.mu.Lock()
	defer w.mu.Unlock()
	return len(w.waits)
}

func (w *waitRecorder) total() time.Duration {
	w.mu.Lock()
	defer w.mu.Unlock()
	var total time.Duration
	for _, d := range w.waits {
		total += d
	}
	return total
}

func (w *waitRecorder) snapshot() []time.Duration {
	w.mu.Lock()
	defer w.mu.Unlock()
	out := make([]time.Duration, len(w.waits))
	copy(out, w.waits)
	return out
}

func newBandwidthEnvWithWait(t *testing.T, uploadBPS, downloadBPS int64, wait func(context.Context, time.Duration) error) (*testEnv, *fakeClock) {
	t.Helper()
	clock := newFakeClock()
	root := t.TempDir()
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	env := newTestEnvFrom(t, clock, engine, root, testUploadSecret, func(cfg *Config) {
		cfg.AttachmentPolicy = allowPolicy()
		cfg.UploadBytesPerSecond = uploadBPS
		cfg.DownloadBytesPerSecond = downloadBPS
		cfg.BandwidthWait = wait
	})
	return env, clock
}

func newBandwidthTestEnv(t *testing.T, uploadBPS, downloadBPS int64) (*testEnv, *waitRecorder) {
	t.Helper()
	rec := &waitRecorder{}
	clock := newFakeClock()
	root := t.TempDir()
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	env := newTestEnvFrom(t, clock, engine, root, testUploadSecret, func(cfg *Config) {
		cfg.AttachmentPolicy = allowPolicy()
		cfg.UploadBytesPerSecond = uploadBPS
		cfg.DownloadBytesPerSecond = downloadBPS
		cfg.BandwidthWait = func(ctx context.Context, d time.Duration) error {
			if err := ctx.Err(); err != nil {
				return err
			}
			rec.mu.Lock()
			rec.waits = append(rec.waits, d)
			rec.mu.Unlock()
			clock.Advance(d)
			return nil
		}
	})
	return env, rec
}

func TestNewHandlerRejectsNegativeBandwidth(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	cases := []Config{
		{Engine: engine, ServerID: testServerID, UploadBytesPerSecond: -1},
		{Engine: engine, ServerID: testServerID, DownloadBytesPerSecond: -1},
	}
	for _, cfg := range cases {
		if _, err := NewHandler(cfg); err == nil {
			t.Fatalf("NewHandler accepted negative bandwidth config %+v", cfg)
		}
	}
}

func TestBandwidthShapesChunkUploadAndDownloadWithSharedBuckets(t *testing.T) {
	env, waits := newBandwidthTestEnv(t, testBandwidthRate, testBandwidthRate)
	token := env.token(nil)
	// 1 MiB + 256 KiB: the final chunk is smaller than the one-second burst
	// but still has to wait because it shares the emptied upload bucket.
	f := newTestFile(testChunkSize+256*1024, testChunkSize)
	session := env.mustCreate(token, newTestUUID(t), "report.pdf", "application/pdf", f)

	// Chunk 0 is 1 MiB: the first 256 KiB burst is free, the remaining 768 KiB
	// are paced in 32 KiB reads at 256 KiB/s => 24 waits of 125ms (3s).
	env.mustPutChunk(token, session.UploadSessionID, 0, f.chunks[0], f.hashes[0])
	if got := waits.count(); got != 24 {
		t.Fatalf("chunk 0 waits = %d, want 24", got)
	}
	if got := waits.total(); got != 3*time.Second {
		t.Fatalf("chunk 0 slept = %v, want 3s", got)
	}
	for _, d := range waits.snapshot() {
		if d != 125*time.Millisecond {
			t.Fatalf("unexpected chunk 0 wait %v, want 125ms", d)
		}
	}

	// Chunk 1 is 256 KiB and arrives in a separate request against the same
	// shared bucket: all 8 reads must wait => 8 * 125ms = 1s.
	env.mustPutChunk(token, session.UploadSessionID, 1, f.chunks[1], f.hashes[1])
	if got := waits.count(); got != 32 {
		t.Fatalf("waits after chunk 1 = %d, want 32", got)
	}
	if got := waits.total(); got != 4*time.Second {
		t.Fatalf("slept after chunk 1 = %v, want 4s", got)
	}

	complete := env.mustComplete(token, newTestUUID(t), session.UploadSessionID, "report.pdf", "application/pdf", f)
	if complete.SizeBytes != f.total {
		t.Fatalf("completed size = %d, want %d", complete.SizeBytes, f.total)
	}
	// Completion is JSON-only and must not consume bandwidth tokens.
	if got := waits.count(); got != 32 {
		t.Fatalf("complete consumed bandwidth waits: %d", got)
	}

	// Download uses its own bucket: the full 1.25 MiB body with a 256 KiB
	// burst leaves 1 MiB to pace => 32 waits (4s), added to the 4s already
	// spent on uploads, proving upload and download buckets are independent.
	expected := append(append([]byte{}, f.chunks[0]...), f.chunks[1]...)
	req := httptest.NewRequest(http.MethodGet, "/v1/host/attachments/"+complete.AttachmentID, nil)
	rec := env.do(req)
	if rec.Code != http.StatusOK {
		t.Fatalf("download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	if !bytes.Equal(rec.Body.Bytes(), expected) {
		t.Fatal("throttled download body mismatch")
	}
	if got := waits.count(); got != 64 {
		t.Fatalf("waits after download = %d, want 64 (32 upload + 32 download)", got)
	}
	if got := waits.total(); got != 8*time.Second {
		t.Fatalf("slept after download = %v, want 8s", got)
	}
}

func TestBandwidthZeroRateNeverWaits(t *testing.T) {
	env, waits := newBandwidthTestEnv(t, 0, 0)
	// Even though a wait hook is configured, zero rates must never consult it.
	token := env.token(nil)
	f := newTestFile(testChunkSize, testChunkSize)
	complete := env.uploadTestFile(token, "report.pdf", "application/pdf", f)
	req := httptest.NewRequest(http.MethodGet, "/v1/host/attachments/"+complete.AttachmentID, nil)
	rec := env.do(req)
	if rec.Code != http.StatusOK || !bytes.Equal(rec.Body.Bytes(), f.chunks[0]) {
		t.Fatalf("unthrottled download failed: status=%d body=%d", rec.Code, rec.Body.Len())
	}
	if got := waits.count(); got != 0 {
		t.Fatalf("zero-rate bandwidth caused %d waits", got)
	}
}

func TestChunkUploadCancelledWhileWaitingLeavesSessionUntouched(t *testing.T) {
	var cancel context.CancelFunc
	env, _ := newBandwidthEnvWithWait(t, testBandwidthRate, 0, func(ctx context.Context, d time.Duration) error {
		if cancel != nil {
			cancel()
		}
		return ctx.Err()
	})
	token := env.token(nil)
	f := newTestFile(testChunkSize, testChunkSize)
	session := env.mustCreate(token, newTestUUID(t), "report.pdf", "application/pdf", f)

	ctx, c := context.WithCancel(context.Background())
	cancel = c
	req := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), bytes.NewReader(f.chunks[0])).WithContext(ctx)
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Chunk-Sha256", f.hashes[0])
	rec := env.do(req)
	assertAPIError(t, rec, http.StatusInternalServerError, "internal_error")

	got, err := env.engine.GetSession(context.Background(), session.UploadSessionID)
	if err != nil {
		t.Fatalf("GetSession: %v", err)
	}
	if got.Status != filetransfer.StatusActive || got.UploadedBytes != 0 || len(got.ReceivedChunkIndexes) != 0 {
		t.Fatalf("cancelled throttled chunk changed session state: %+v", got)
	}
}

func TestAttachmentDownloadCancelledWhileWaitingStopsStream(t *testing.T) {
	var cancel context.CancelFunc
	var waits int
	env, _ := newBandwidthEnvWithWait(t, 0, testBandwidthRate, func(ctx context.Context, d time.Duration) error {
		waits++
		if waits == 1 && cancel != nil {
			cancel()
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		return nil
	})
	token := env.token(nil)
	f := newTestFile(testChunkSize, testChunkSize)
	complete := env.uploadTestFile(token, "report.pdf", "application/pdf", f)

	ctx, c := context.WithCancel(context.Background())
	cancel = c
	req := httptest.NewRequest(http.MethodGet, "/v1/host/attachments/"+complete.AttachmentID, nil).WithContext(ctx)
	rec := env.do(req)
	if rec.Code != http.StatusOK {
		t.Fatalf("download status = %d, want 200", rec.Code)
	}
	// The first 256 KiB burst is emitted before the first wait; cancellation
	// during that wait must stop the stream without writing the remainder.
	if got, want := rec.Body.Len(), int(testBandwidthRate); got != want {
		t.Fatalf("cancelled download body = %d bytes, want %d", got, want)
	}
	if waits != 1 {
		t.Fatalf("download waits = %d, want 1", waits)
	}
	if !bytes.Equal(rec.Body.Bytes(), f.chunks[0][:testBandwidthRate]) {
		t.Fatal("partial download body does not match the leading bytes")
	}
}
