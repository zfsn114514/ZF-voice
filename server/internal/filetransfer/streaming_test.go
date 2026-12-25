package filetransfer

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"runtime"
	"testing"
)

// TestWriteChunkReadBufferIsBounded proves the engine never asks the request
// body for the whole chunk: the largest Read buffer is the fixed 32 KiB copy
// buffer, far below the 1 MiB chunk size.
func TestWriteChunkReadBufferIsBounded(t *testing.T) {
	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	const chunkSize = MinChunkSize
	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(chunkSize)
	session := createSessionOK(t, e, req)

	reader := newPatternReader(0, chunkSize)
	if _, err := e.WriteChunk(context.Background(), session.UploadSessionID, 0, patternChunkSHA256(0, chunkSize), reader); err != nil {
		t.Fatalf("WriteChunk: %v", err)
	}
	if reader.maxReadLen == 0 || reader.maxReadLen > copyBufSize {
		t.Fatalf("largest requested read buffer = %d, want 1..%d", reader.maxReadLen, copyBufSize)
	}
	if int64(reader.maxReadLen) >= chunkSize {
		t.Fatalf("engine requested a whole-chunk buffer of %d bytes", reader.maxReadLen)
	}
}

// TestStreamingMemoryDoesNotScaleWithFileSize uploads, commits and downloads a
// 16 MiB file while checking that live heap usage stays far below the file
// size, i.e. memory does not grow linearly with the attachment.
func TestStreamingMemoryDoesNotScaleWithFileSize(t *testing.T) {
	const chunkSize = MinChunkSize
	const chunkCount = 16
	const total = int64(chunkCount) * chunkSize // 16 MiB, well above the heap bound
	const maxHeapDelta = 6 << 20                // 6 MiB allowance for a 16 MiB file

	clock := newFakeClock()
	e := newTestEngine(t, "", clock, nil)
	ctx := context.Background()
	expectedSHA := patternFileSHA256(total, chunkSize)

	var base runtime.MemStats
	runtime.GC()
	runtime.GC()
	runtime.ReadMemStats(&base)

	req := defaultCreateRequest()
	req.TotalBytes = int64Ptr(total)
	session := createSessionOK(t, e, req)
	id := session.UploadSessionID

	for i := 0; i < chunkCount; i++ {
		reader := newPatternReader(i, chunkSize)
		if _, err := e.WriteChunk(ctx, id, i, patternChunkSHA256(i, chunkSize), reader); err != nil {
			t.Fatalf("chunk %d: %v", i, err)
		}
		if reader.maxReadLen > copyBufSize {
			t.Fatalf("chunk %d requested %d-byte read buffer, want <= %d", i, reader.maxReadLen, copyBufSize)
		}
	}
	result := completeOK(t, e, id, CompleteRequest{TotalBytes: int64Ptr(total), SHA256Hex: expectedSHA})
	if result.SizeBytes != total || result.SHA256Hex != expectedSHA {
		t.Fatalf("result = %+v", result)
	}

	var afterUpload runtime.MemStats
	runtime.GC()
	runtime.GC()
	runtime.ReadMemStats(&afterUpload)
	uploadDelta := int64(afterUpload.HeapAlloc) - int64(base.HeapAlloc)
	t.Logf("upload+commit of %d MiB: heap delta %d bytes (limit %d)", total>>20, uploadDelta, maxHeapDelta)
	if uploadDelta > maxHeapDelta {
		t.Fatalf("upload/commit heap grew by %d bytes for a %d byte file; memory appears to scale with file size", uploadDelta, total)
	}

	// Opening the download must not preload the object either.
	dl, err := e.OpenDownload(ctx, result.AttachmentID, "")
	if err != nil {
		t.Fatalf("OpenDownload: %v", err)
	}
	var afterOpen runtime.MemStats
	runtime.GC()
	runtime.GC()
	runtime.ReadMemStats(&afterOpen)
	openDelta := int64(afterOpen.HeapAlloc) - int64(afterUpload.HeapAlloc)
	t.Logf("open download of %d MiB: heap delta %d bytes (limit %d)", total>>20, openDelta, maxHeapDelta)
	if openDelta > maxHeapDelta {
		t.Fatalf("opening a download grew the heap by %d bytes", openDelta)
	}

	// Stream the body in a small buffer, hashing as we go.
	h := sha256.New()
	buf := make([]byte, 32*1024)
	var readTotal int64
	for {
		n, rerr := dl.Body.Read(buf)
		if n > 0 {
			_, _ = h.Write(buf[:n])
			readTotal += int64(n)
		}
		if rerr != nil {
			if rerr != io.EOF {
				t.Fatalf("download read: %v", rerr)
			}
			break
		}
	}
	if err := dl.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	if readTotal != total {
		t.Fatalf("downloaded %d bytes, want %d", readTotal, total)
	}
	if got := hex.EncodeToString(h.Sum(nil)); got != expectedSHA {
		t.Fatalf("downloaded sha = %s, want %s", got, expectedSHA)
	}

	var afterRead runtime.MemStats
	runtime.GC()
	runtime.GC()
	runtime.ReadMemStats(&afterRead)
	readDelta := int64(afterRead.HeapAlloc) - int64(afterUpload.HeapAlloc)
	t.Logf("streamed download of %d MiB: heap delta %d bytes (limit %d)", total>>20, readDelta, maxHeapDelta)
	if readDelta > maxHeapDelta {
		t.Fatalf("streaming a download grew the heap by %d bytes", readDelta)
	}
}
