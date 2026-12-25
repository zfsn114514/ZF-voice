package filetransfer

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
)

// Download is an open streaming download of a committed attachment. Body is
// always a streaming reader over the open file (a section reader for Range
// requests); callers must Close it.
type Download struct {
	Attachment Attachment
	// Status is 200 for a full representation or 206 for a single Range.
	Status int
	// Offset and Length describe the byte window carried by Body.
	Offset int64
	Length int64
	// ContentType, ETag, AcceptRanges, ContentDisposition, ContentLength and
	// ContentRange hold the header values required by the contract.
	ContentType        string
	ETag               string
	AcceptRanges       string
	ContentDisposition string
	ContentLength      int64
	ContentRange       string
	Body               io.ReadCloser
}

// Close closes the underlying file handle.
func (d *Download) Close() error {
	if d == nil || d.Body == nil {
		return nil
	}
	return d.Body.Close()
}

// ApplyHeaders writes the download headers into h. The caller writes
// d.Status (200 or 206) as the HTTP status code. Content-Range is only set for
// 206 responses and is removed otherwise.
func (d *Download) ApplyHeaders(h http.Header) {
	if d == nil || h == nil {
		return
	}
	h.Set("Content-Type", d.ContentType)
	h.Set("Content-Length", strconv.FormatInt(d.ContentLength, 10))
	h.Set("Content-Disposition", d.ContentDisposition)
	h.Set("Accept-Ranges", d.AcceptRanges)
	h.Set("ETag", d.ETag)
	if d.ContentRange != "" {
		h.Set("Content-Range", d.ContentRange)
	} else {
		h.Del("Content-Range")
	}
}

// OpenDownload re-checks permissions and opens a streaming download of the
// committed attachment. rangeHeader is the raw HTTP Range header value (empty
// for a full download); when several Range header fields are present, join
// them with "," so multi-range requests are rejected. Only a single "bytes"
// range is supported; malformed or multi-range values return
// range_not_satisfiable. Permissions are re-evaluated on every call.
func (e *Engine) OpenDownload(ctx context.Context, attachmentID string, rangeHeader string) (*Download, error) {
	ctx = nonNilContext(ctx)
	if err := ctx.Err(); err != nil {
		return nil, newError(CodeInternalError, "request canceled", err)
	}
	ah := e.attachmentHandleFor(attachmentID)
	if ah == nil {
		return nil, newError(CodeNotFound, "attachment not found", nil)
	}
	ah.mu.Lock()
	defer ah.mu.Unlock()
	rec := ah.record
	if rec.DeletedAt != nil {
		return nil, newError(CodeNotFound, "attachment not found", nil)
	}
	if rec.FormatVersion != formatVersion || rec.AttachmentID != attachmentID {
		return nil, newError(CodeInternalError, "attachment metadata is invalid", nil)
	}
	if err := e.checkAuthorize(ctx, AccessRequest{
		Operation:    OpDownload,
		AttachmentID: rec.AttachmentID,
		ServerID:     rec.ServerID,
		ChannelID:    rec.ChannelID,
		UploaderID:   rec.UploaderID,
		ChunkIndex:   -1,
		Filename:     rec.Filename,
		MimeType:     rec.MimeType,
	}); err != nil {
		return nil, err
	}
	f, err := os.Open(e.objectPath(rec.AttachmentID))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, newError(CodeNotFound, "attachment object not found", err)
		}
		return nil, newError(CodeInternalError, "open attachment object", err)
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, newError(CodeInternalError, "stat attachment object", err)
	}
	if !info.Mode().IsRegular() || info.Size() != rec.SizeBytes {
		_ = f.Close()
		return nil, newError(CodeInternalError, "attachment object is inconsistent with metadata", nil)
	}
	size := info.Size()
	rng, hasRange, err := ParseRange(rangeHeader, size)
	if err != nil {
		_ = f.Close()
		return nil, err
	}
	offset, length := int64(0), size
	status := http.StatusOK
	contentRange := ""
	if hasRange {
		offset = rng.Start
		length = rng.Length()
		status = http.StatusPartialContent
		contentRange = fmt.Sprintf("bytes %d-%d/%d", rng.Start, rng.End, size)
	}
	body := &sectionReadCloser{Reader: io.NewSectionReader(f, offset, length), closer: f}
	return &Download{
		Attachment:         rec.public(),
		Status:             status,
		Offset:             offset,
		Length:             length,
		ContentType:        rec.MimeType,
		ETag:               `"` + rec.SHA256Hex + `"`,
		AcceptRanges:       "bytes",
		ContentDisposition: contentDispositionValue(rec.StorageName, rec.Filename),
		ContentLength:      length,
		ContentRange:       contentRange,
		Body:               body,
	}, nil
}

// DeleteAttachment removes a committed attachment object and releases its
// storage quota. It re-checks permissions first. Subsequent downloads or
// deletes report not_found.
func (e *Engine) DeleteAttachment(ctx context.Context, attachmentID string) error {
	ctx = nonNilContext(ctx)
	if err := ctx.Err(); err != nil {
		return newError(CodeInternalError, "request canceled", err)
	}
	ah := e.attachmentHandleFor(attachmentID)
	if ah == nil {
		return newError(CodeNotFound, "attachment not found", nil)
	}
	ah.mu.Lock()
	defer ah.mu.Unlock()
	rec := ah.record
	if rec.DeletedAt != nil {
		return newError(CodeNotFound, "attachment not found", nil)
	}
	if err := e.checkAuthorize(ctx, AccessRequest{
		Operation:    OpDelete,
		AttachmentID: rec.AttachmentID,
		ServerID:     rec.ServerID,
		ChannelID:    rec.ChannelID,
		UploaderID:   rec.UploaderID,
		ChunkIndex:   -1,
		Filename:     rec.Filename,
		MimeType:     rec.MimeType,
	}); err != nil {
		return err
	}
	if err := os.Remove(e.objectPath(rec.AttachmentID)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return newError(CodeInternalError, "remove attachment object", err)
	}
	deletedAt := formatTime(e.now())
	updated := rec
	updated.DeletedAt = &deletedAt
	if err := e.persistAttachment(updated); err != nil {
		return newError(CodeInternalError, "persist deleted attachment metadata", err)
	}
	ah.record = updated
	e.releaseQuota(ctx, QuotaRelease{
		ServerID:     rec.ServerID,
		ChannelID:    rec.ChannelID,
		UploaderID:   rec.UploaderID,
		AttachmentID: rec.AttachmentID,
		Bytes:        rec.SizeBytes,
		Reason:       ReleaseReasonDeleted,
	})
	return nil
}

type sectionReadCloser struct {
	io.Reader
	closer io.Closer
}

func (s *sectionReadCloser) Close() error {
	if s == nil || s.closer == nil {
		return nil
	}
	return s.closer.Close()
}

// contentDispositionValue builds an RFC 6266 attachment disposition with an
// ASCII fallback and an RFC 5987 UTF-8 filename parameter.
func contentDispositionValue(asciiFallback, displayName string) string {
	if asciiFallback == "" {
		asciiFallback = asciiFallbackName(displayName)
	}
	return fmt.Sprintf("attachment; filename=%q; filename*=UTF-8''%s", asciiFallback, rfc5987Encode(displayName))
}

func rfc5987Encode(s string) string {
	const upperHex = "0123456789ABCDEF"
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
			strings.IndexByte("!#$&+-.^_`|~", c) >= 0 {
			b.WriteByte(c)
			continue
		}
		b.WriteByte('%')
		b.WriteByte(upperHex[c>>4])
		b.WriteByte(upperHex[c&0x0f])
	}
	return b.String()
}
