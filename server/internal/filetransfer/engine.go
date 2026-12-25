// Package filetransfer implements the host-side file data plane for ZFVoice v1
// chat attachments: resumable chunked upload sessions up to 5,000,000,000
// bytes, constant-memory streaming disk writes, per-chunk and full-file SHA-256
// verification, atomic commit, and authenticated single-Range downloads.
//
// The package contains storage and policy engines only. It does not open any
// network listener; HTTP handlers live in internal/hostdata. Every operation
// re-checks the injected permission callback (Authorize), and quota, MIME and
// binary content-signature policy can be injected through Config as well.
package filetransfer

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// Engine is the concurrent, crash-recoverable host file transfer store. It is
// safe for concurrent use: operations on one upload session are serialized by
// a per-session mutex (so a chunk write, completion scan or abort can never
// observe or leave half-written state), while different sessions and downloads
// proceed independently.
type Engine struct {
	root        string
	uploadsDir  string
	objectsDir  string
	metadataDir string

	chunkSize        int64
	sessionTTL       time.Duration
	clock            func() time.Time
	authorize        AuthorizeFunc
	quota            QuotaChecker
	onQuotaRelease   QuotaReleaseFunc
	mimeValidator    MIMEValidator
	contentValidator ContentValidator

	mu          sync.RWMutex
	sessions    map[string]*sessionHandle
	attachments map[string]*attachmentHandle
}

type sessionHandle struct {
	mu        sync.Mutex
	state     sessionState
	expiresAt time.Time
}

type attachmentHandle struct {
	mu     sync.Mutex
	record attachmentRecord
}

// NewEngine creates the storage directories, opens the engine and reloads
// persisted upload sessions and attachment metadata so interrupted uploads can
// resume after a process restart.
func NewEngine(cfg Config) (*Engine, error) {
	if strings.TrimSpace(cfg.RootDir) == "" {
		return nil, fmt.Errorf("filetransfer: RootDir is required")
	}
	root, err := filepath.Abs(cfg.RootDir)
	if err != nil {
		return nil, fmt.Errorf("filetransfer: resolve root dir: %w", err)
	}
	chunkSize := cfg.ChunkSize
	if chunkSize == 0 {
		chunkSize = DefaultChunkSize
	}
	if chunkSize < MinChunkSize || chunkSize > MaxChunkSize {
		return nil, fmt.Errorf("filetransfer: ChunkSize must be between %d and %d bytes", MinChunkSize, MaxChunkSize)
	}
	ttl := cfg.SessionTTL
	if ttl == 0 {
		ttl = DefaultSessionTTL
	}
	if ttl < 0 {
		return nil, fmt.Errorf("filetransfer: SessionTTL must not be negative")
	}
	clock := cfg.Clock
	if clock == nil {
		clock = time.Now
	}
	mimeValidator := cfg.MIME
	if mimeValidator == nil {
		mimeValidator = DefaultMIMEValidator
	}
	contentValidator := cfg.Content
	if contentValidator == nil {
		contentValidator = DefaultContentValidator
	}

	e := &Engine{
		root:             root,
		uploadsDir:       filepath.Join(root, "uploads"),
		objectsDir:       filepath.Join(root, "objects"),
		metadataDir:      filepath.Join(root, "metadata"),
		chunkSize:        chunkSize,
		sessionTTL:       ttl,
		clock:            clock,
		authorize:        cfg.Authorize,
		quota:            cfg.Quota,
		onQuotaRelease:   cfg.OnQuotaRelease,
		mimeValidator:    mimeValidator,
		contentValidator: contentValidator,
		sessions:         make(map[string]*sessionHandle),
		attachments:      make(map[string]*attachmentHandle),
	}
	for _, dir := range []string{e.root, e.uploadsDir, e.objectsDir, e.metadataDir} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, fmt.Errorf("filetransfer: create directory %s: %w", dir, err)
		}
	}
	if err := e.loadSessions(); err != nil {
		return nil, err
	}
	if err := e.loadAttachments(); err != nil {
		return nil, err
	}
	return e, nil
}

// RootDir returns the absolute root directory backing the engine.
func (e *Engine) RootDir() string { return e.root }

func nonNilContext(ctx context.Context) context.Context {
	if ctx == nil {
		return context.Background()
	}
	return ctx
}

func (e *Engine) now() time.Time {
	return e.clock().UTC().Truncate(time.Millisecond)
}

func formatTime(t time.Time) string {
	return t.UTC().Format(timeLayout)
}

func (e *Engine) sessionDir(id string) string {
	return filepath.Join(e.uploadsDir, id)
}

func (e *Engine) chunksDir(id string) string {
	return filepath.Join(e.sessionDir(id), "chunks")
}

func (e *Engine) sessionFile(id string) string {
	return filepath.Join(e.sessionDir(id), "session.json")
}

func (e *Engine) stagingPath(id string) string {
	return filepath.Join(e.sessionDir(id), "assemble.tmp")
}

func (e *Engine) chunkPath(id string, index int) string {
	return filepath.Join(e.chunksDir(id), fmt.Sprintf("%d.chunk", index))
}

func (e *Engine) chunkPartPath(id string, index int) string {
	return filepath.Join(e.chunksDir(id), fmt.Sprintf("%d.part", index))
}

func (e *Engine) objectPath(attachmentID string) string {
	return filepath.Join(e.objectsDir, attachmentID)
}

func (e *Engine) metadataPath(attachmentID string) string {
	return filepath.Join(e.metadataDir, attachmentID+".json")
}

func validStatus(s Status) bool {
	switch s {
	case StatusActive, StatusCompleted, StatusAborted, StatusExpired:
		return true
	default:
		return false
	}
}

func (e *Engine) loadSessions() error {
	entries, err := os.ReadDir(e.uploadsDir)
	if err != nil {
		return fmt.Errorf("filetransfer: read uploads dir: %w", err)
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		id := entry.Name()
		data, err := os.ReadFile(e.sessionFile(id))
		if errors.Is(err, os.ErrNotExist) {
			// Leftover directory from an interrupted creation before state was
			// written; there is no session to resume.
			continue
		}
		if err != nil {
			return fmt.Errorf("filetransfer: read session %s: %w", id, err)
		}
		var st sessionState
		if err := json.Unmarshal(data, &st); err != nil {
			return fmt.Errorf("filetransfer: decode session %s: %w", id, err)
		}
		if st.FormatVersion != formatVersion {
			return fmt.Errorf("filetransfer: session %s has unsupported format version %d", id, st.FormatVersion)
		}
		if st.UploadSessionID != id || !IsUUIDv7(st.UploadSessionID) {
			return fmt.Errorf("filetransfer: session %s has an invalid id", id)
		}
		if !validStatus(st.Status) {
			return fmt.Errorf("filetransfer: session %s has invalid status %q", id, st.Status)
		}
		if st.MaxBytes != MaxUploadBytes || st.ChunkSize < MinChunkSize || st.ChunkSize > MaxChunkSize {
			return fmt.Errorf("filetransfer: session %s has invalid limits", id)
		}
		if st.TotalBytes != nil && (*st.TotalBytes < 0 || *st.TotalBytes > MaxUploadBytes) {
			return fmt.Errorf("filetransfer: session %s has invalid totalBytes", id)
		}
		if st.SHA256Hex != "" && !validSHA256Hex(st.SHA256Hex) {
			return fmt.Errorf("filetransfer: session %s has invalid sha256Hex", id)
		}
		expiresAt, err := time.Parse(time.RFC3339Nano, st.ExpiresAt)
		if err != nil {
			return fmt.Errorf("filetransfer: session %s has invalid expiresAt: %w", id, err)
		}
		sort.Slice(st.Chunks, func(i, j int) bool { return st.Chunks[i].Index < st.Chunks[j].Index })
		var sum int64
		for i, rec := range st.Chunks {
			if rec.Index < MinChunkIndex || rec.Index > MaxChunkIndex {
				return fmt.Errorf("filetransfer: session %s has out-of-range chunk index", id)
			}
			if i > 0 && rec.Index <= st.Chunks[i-1].Index {
				return fmt.Errorf("filetransfer: session %s has duplicate chunk records", id)
			}
			if rec.Size <= 0 || rec.Size > st.ChunkSize || !validSHA256Hex(rec.SHA256Hex) {
				return fmt.Errorf("filetransfer: session %s has invalid chunk record", id)
			}
			if int64(rec.Index)*st.ChunkSize+rec.Size > MaxUploadBytes {
				return fmt.Errorf("filetransfer: session %s has a chunk record beyond 5,000,000,000 bytes", id)
			}
			sum += rec.Size
		}
		if sum != st.UploadedBytes {
			return fmt.Errorf("filetransfer: session %s uploadedBytes does not match chunk records", id)
		}
		e.sessions[id] = &sessionHandle{state: st, expiresAt: expiresAt}
	}
	return nil
}

func (e *Engine) loadAttachments() error {
	entries, err := os.ReadDir(e.metadataDir)
	if err != nil {
		return fmt.Errorf("filetransfer: read metadata dir: %w", err)
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
			continue
		}
		data, err := os.ReadFile(filepath.Join(e.metadataDir, entry.Name()))
		if err != nil {
			return fmt.Errorf("filetransfer: read attachment metadata %s: %w", entry.Name(), err)
		}
		var rec attachmentRecord
		if err := json.Unmarshal(data, &rec); err != nil {
			return fmt.Errorf("filetransfer: decode attachment metadata %s: %w", entry.Name(), err)
		}
		if rec.FormatVersion != formatVersion || !IsUUIDv7(rec.AttachmentID) || entry.Name() != rec.AttachmentID+".json" {
			return fmt.Errorf("filetransfer: attachment metadata %s is invalid", entry.Name())
		}
		if rec.SizeBytes < 0 || rec.SizeBytes > MaxUploadBytes || !validSHA256Hex(rec.SHA256Hex) {
			return fmt.Errorf("filetransfer: attachment metadata %s has invalid content fields", entry.Name())
		}
		if rec.StorageKey != "objects/"+rec.AttachmentID {
			return fmt.Errorf("filetransfer: attachment metadata %s has invalid storage key", entry.Name())
		}
		e.attachments[rec.AttachmentID] = &attachmentHandle{record: rec}
	}
	return nil
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, perm)
	if err != nil {
		return err
	}
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

func cloneState(s sessionState) sessionState {
	c := s
	if s.TotalBytes != nil {
		v := *s.TotalBytes
		c.TotalBytes = &v
	}
	c.Chunks = make([]chunkRecord, len(s.Chunks))
	copy(c.Chunks, s.Chunks)
	return c
}

func (h *sessionHandle) snapshot() UploadSession {
	st := h.state
	indexes := make([]int, len(st.Chunks))
	for i, rec := range st.Chunks {
		indexes[i] = rec.Index
	}
	var total *int64
	if st.TotalBytes != nil {
		v := *st.TotalBytes
		total = &v
	}
	return UploadSession{
		UploadSessionID:      st.UploadSessionID,
		ServerID:             st.ServerID,
		ChannelID:            st.ChannelID,
		UploaderID:           st.UploaderID,
		Status:               st.Status,
		MaxBytes:             st.MaxBytes,
		ChunkSize:            st.ChunkSize,
		TotalBytes:           total,
		UploadedBytes:        st.UploadedBytes,
		ReceivedChunkIndexes: indexes,
		CreatedAt:            st.CreatedAt,
		ExpiresAt:            st.ExpiresAt,
	}
}

func (e *Engine) persistSession(h *sessionHandle) error {
	data, err := json.MarshalIndent(&h.state, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return writeFileAtomic(e.sessionFile(h.state.UploadSessionID), data, 0o600)
}

func (e *Engine) persistAttachment(rec attachmentRecord) error {
	data, err := json.MarshalIndent(&rec, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return writeFileAtomic(e.metadataPath(rec.AttachmentID), data, 0o600)
}

func (e *Engine) checkAuthorize(ctx context.Context, req AccessRequest) error {
	if e.authorize == nil {
		return nil
	}
	if err := e.authorize(ctx, req); err != nil {
		return newError(CodeForbidden, "operation is not permitted", err)
	}
	return nil
}

func (e *Engine) checkQuota(ctx context.Context, req QuotaRequest) error {
	if e.quota == nil {
		return nil
	}
	if err := e.quota(ctx, req); err != nil {
		return newError(CodeQuotaExceeded, "storage quota exceeded", err)
	}
	return nil
}

func (e *Engine) releaseQuota(ctx context.Context, rel QuotaRelease) {
	if e.onQuotaRelease == nil || rel.Bytes <= 0 {
		return
	}
	e.onQuotaRelease(ctx, rel)
}

func (e *Engine) sessionHandleFor(id string) *sessionHandle {
	if !IsUUIDv7(id) {
		return nil
	}
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.sessions[id]
}

func (e *Engine) attachmentHandleFor(id string) *attachmentHandle {
	if !IsUUIDv7(id) {
		return nil
	}
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.attachments[id]
}

// expireIfDue moves an overdue active session to expired, deleting its
// temporary files and releasing its reserved quota. It returns true when the
// session status is expired. The caller must hold h.mu.
func (e *Engine) expireIfDue(ctx context.Context, h *sessionHandle, now time.Time) bool {
	if h.state.Status != StatusActive {
		return h.state.Status == StatusExpired
	}
	if now.Before(h.expiresAt) {
		return false
	}
	old := cloneState(h.state)
	h.state.Status = StatusExpired
	h.state.UpdatedAt = formatTime(now)
	h.state.Chunks = make([]chunkRecord, 0)
	h.state.UploadedBytes = 0
	h.state.ReservedBytes = 0
	// Best effort persistence: the in-memory transition and cleanup still occur
	// if the metadata rewrite fails; a reopen re-runs the expiry check.
	_ = e.persistSession(h)
	_ = os.RemoveAll(e.chunksDir(h.state.UploadSessionID))
	_ = os.Remove(e.stagingPath(h.state.UploadSessionID))
	e.releaseQuota(ctx, QuotaRelease{
		ServerID:        old.ServerID,
		ChannelID:       old.ChannelID,
		UploaderID:      old.UploaderID,
		UploadSessionID: old.UploadSessionID,
		Bytes:           old.ReservedBytes,
		Reason:          ReleaseReasonExpired,
	})
	return true
}

// CreateSession validates the request, checks permissions and quota, and
// persists a new active upload session. The resulting session can be resumed
// after the engine is reopened from the same RootDir.
func (e *Engine) CreateSession(ctx context.Context, req CreateRequest) (UploadSession, error) {
	ctx = nonNilContext(ctx)
	if err := ctx.Err(); err != nil {
		return UploadSession{}, newError(CodeInternalError, "request canceled", err)
	}
	now := e.now()
	if !IsUUIDv7(req.ServerID) || !IsUUIDv7(req.ChannelID) || !IsUUIDv7(req.UploaderID) {
		return UploadSession{}, newError(CodeValidationError, "serverId, channelId and uploaderId must be UUIDv7 strings", nil)
	}
	sessionID, err := newUUIDv7(now)
	if err != nil {
		return UploadSession{}, newError(CodeInternalError, "generate upload session id", err)
	}
	if err := e.checkAuthorize(ctx, AccessRequest{
		Operation:       OpCreate,
		UploadSessionID: sessionID,
		ServerID:        req.ServerID,
		ChannelID:       req.ChannelID,
		UploaderID:      req.UploaderID,
		ChunkIndex:      -1,
		Filename:        req.Filename,
		MimeType:        req.MimeType,
	}); err != nil {
		return UploadSession{}, err
	}
	safeName, err := SanitizeFilename(req.Filename)
	if err != nil {
		return UploadSession{}, err
	}
	if err := e.validateMIME(req.MimeType, safeName.DisplayName); err != nil {
		return UploadSession{}, err
	}
	chunkSize := req.ChunkSize
	if chunkSize == 0 {
		chunkSize = e.chunkSize
	}
	if chunkSize < MinChunkSize || chunkSize > MaxChunkSize {
		return UploadSession{}, newError(CodeValidationError, "chunkSize must be between 1048576 and 16777216 bytes", nil)
	}
	ttl := req.TTL
	if ttl == 0 {
		ttl = e.sessionTTL
	}
	if ttl < 0 {
		return UploadSession{}, newError(CodeValidationError, "session ttl must not be negative", nil)
	}
	var totalCopy *int64
	if req.TotalBytes != nil {
		total := *req.TotalBytes
		if total < 0 {
			return UploadSession{}, newError(CodeValidationError, "totalBytes must not be negative", nil)
		}
		if total > MaxUploadBytes {
			return UploadSession{}, newError(CodePayloadTooLarge, "totalBytes exceeds 5,000,000,000 bytes", nil)
		}
		needed := (total + chunkSize - 1) / chunkSize
		if needed > MaxChunkCount {
			return UploadSession{}, newError(CodePayloadTooLarge, "totalBytes requires more than 597 chunks at this chunkSize", nil)
		}
		v := total
		totalCopy = &v
	}
	if req.SHA256Hex != "" && !validSHA256Hex(req.SHA256Hex) {
		return UploadSession{}, newError(CodeValidationError, "sha256Hex must be 64 lowercase hex characters", nil)
	}
	reserved := MaxUploadBytes
	if totalCopy != nil {
		reserved = *totalCopy
	}
	var quotaTotal *int64
	if totalCopy != nil {
		v := *totalCopy
		quotaTotal = &v
	}
	if err := e.checkQuota(ctx, QuotaRequest{
		ServerID:        req.ServerID,
		ChannelID:       req.ChannelID,
		UploaderID:      req.UploaderID,
		UploadSessionID: sessionID,
		AdditionalBytes: reserved,
		TotalBytes:      quotaTotal,
	}); err != nil {
		return UploadSession{}, err
	}
	rollbackQuota := func() {
		e.releaseQuota(ctx, QuotaRelease{
			ServerID:        req.ServerID,
			ChannelID:       req.ChannelID,
			UploaderID:      req.UploaderID,
			UploadSessionID: sessionID,
			Bytes:           reserved,
			Reason:          ReleaseReasonAborted,
		})
	}

	expiresAt := now.Add(ttl)
	h := &sessionHandle{
		state: sessionState{
			FormatVersion:   formatVersion,
			UploadSessionID: sessionID,
			ServerID:        req.ServerID,
			ChannelID:       req.ChannelID,
			UploaderID:      req.UploaderID,
			Filename:        safeName.DisplayName,
			StorageName:     safeName.StorageName,
			MimeType:        req.MimeType,
			Status:          StatusActive,
			MaxBytes:        MaxUploadBytes,
			ChunkSize:       chunkSize,
			TotalBytes:      totalCopy,
			SHA256Hex:       req.SHA256Hex,
			UploadedBytes:   0,
			Chunks:          make([]chunkRecord, 0),
			ReservedBytes:   reserved,
			CreatedAt:       formatTime(now),
			UpdatedAt:       formatTime(now),
			ExpiresAt:       formatTime(expiresAt),
		},
		expiresAt: expiresAt,
	}
	if err := os.MkdirAll(e.chunksDir(sessionID), 0o700); err != nil {
		_ = os.RemoveAll(e.sessionDir(sessionID))
		rollbackQuota()
		return UploadSession{}, newError(CodeInternalError, "create upload session directory", err)
	}
	if err := e.persistSession(h); err != nil {
		_ = os.RemoveAll(e.sessionDir(sessionID))
		rollbackQuota()
		return UploadSession{}, newError(CodeInternalError, "persist upload session", err)
	}
	e.mu.Lock()
	if _, exists := e.sessions[sessionID]; exists {
		e.mu.Unlock()
		_ = os.RemoveAll(e.sessionDir(sessionID))
		rollbackQuota()
		return UploadSession{}, newError(CodeInternalError, "upload session id collision", nil)
	}
	e.sessions[sessionID] = h
	e.mu.Unlock()
	return h.snapshot(), nil
}

// GetSession returns a resumable progress snapshot. Expired sessions return an
// expired contract error.
func (e *Engine) GetSession(ctx context.Context, sessionID string) (UploadSession, error) {
	ctx = nonNilContext(ctx)
	if err := ctx.Err(); err != nil {
		return UploadSession{}, newError(CodeInternalError, "request canceled", err)
	}
	h := e.sessionHandleFor(sessionID)
	if h == nil {
		return UploadSession{}, newError(CodeNotFound, "upload session not found", nil)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := e.checkAuthorize(ctx, AccessRequest{
		Operation:       OpQuery,
		UploadSessionID: h.state.UploadSessionID,
		ServerID:        h.state.ServerID,
		ChannelID:       h.state.ChannelID,
		UploaderID:      h.state.UploaderID,
		ChunkIndex:      -1,
		Filename:        h.state.Filename,
		MimeType:        h.state.MimeType,
	}); err != nil {
		return UploadSession{}, err
	}
	now := e.now()
	if e.expireIfDue(ctx, h, now) {
		return UploadSession{}, newError(CodeExpired, "upload session expired", nil)
	}
	return h.snapshot(), nil
}

// WriteChunk streams a single chunk from body into a temporary file, hashing
// as it copies with a fixed-size buffer, so memory use is independent of chunk
// and file size. Duplicate chunks with the same clientSha256 are idempotent
// successes; a different hash for an already received index is a conflict.
// Out-of-order chunks are allowed. Nothing is recorded until hash verification
// and the atomic session metadata rewrite succeed.
func (e *Engine) WriteChunk(ctx context.Context, sessionID string, chunkIndex int, clientSHA256 string, body io.Reader) (UploadChunkResult, error) {
	ctx = nonNilContext(ctx)
	if err := ctx.Err(); err != nil {
		return UploadChunkResult{}, newError(CodeInternalError, "chunk upload canceled", err)
	}
	h := e.sessionHandleFor(sessionID)
	if h == nil {
		return UploadChunkResult{}, newError(CodeNotFound, "upload session not found", nil)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := e.checkAuthorize(ctx, AccessRequest{
		Operation:       OpWriteChunk,
		UploadSessionID: h.state.UploadSessionID,
		ServerID:        h.state.ServerID,
		ChannelID:       h.state.ChannelID,
		UploaderID:      h.state.UploaderID,
		ChunkIndex:      chunkIndex,
		Filename:        h.state.Filename,
		MimeType:        h.state.MimeType,
	}); err != nil {
		return UploadChunkResult{}, err
	}
	now := e.now()
	if e.expireIfDue(ctx, h, now) {
		return UploadChunkResult{}, newError(CodeExpired, "upload session expired", nil)
	}
	switch h.state.Status {
	case StatusActive:
	case StatusCompleted:
		return UploadChunkResult{}, newError(CodeConflict, "upload session already completed", nil)
	case StatusAborted:
		return UploadChunkResult{}, newError(CodeConflict, "upload session was aborted", nil)
	default:
		return UploadChunkResult{}, newError(CodeExpired, "upload session expired", nil)
	}
	if chunkIndex < MinChunkIndex {
		return UploadChunkResult{}, newError(CodeValidationError, "chunkIndex must not be negative", nil)
	}
	if chunkIndex > MaxChunkIndex {
		return UploadChunkResult{}, newError(CodePayloadTooLarge, "chunkIndex exceeds the maximum supported index 596", nil)
	}
	if !validSHA256Hex(clientSHA256) {
		return UploadChunkResult{}, newError(CodeValidationError, "X-Chunk-Sha256 must be 64 lowercase hex characters", nil)
	}
	if body == nil {
		return UploadChunkResult{}, newError(CodeValidationError, "chunk body is required", nil)
	}

	// Duplicate chunk handling before consuming the body.
	for _, rec := range h.state.Chunks {
		if rec.Index != chunkIndex {
			continue
		}
		if rec.SHA256Hex == clientSHA256 {
			return UploadChunkResult{
				ChunkIndex:     chunkIndex,
				ChunkSizeBytes: rec.Size,
				UploadedBytes:  h.state.UploadedBytes,
			}, nil
		}
		return UploadChunkResult{}, newError(CodeConflict, "chunk index was already received with a different sha256", nil)
	}

	chunkSize := h.state.ChunkSize
	var maxSize int64
	if h.state.TotalBytes != nil {
		total := *h.state.TotalBytes
		offset := int64(chunkIndex) * chunkSize
		if offset >= total {
			return UploadChunkResult{}, newError(CodePayloadTooLarge, "chunkIndex is beyond the session totalBytes", nil)
		}
		remaining := total - offset
		if remaining > chunkSize {
			remaining = chunkSize
		}
		maxSize = remaining
	} else {
		offset := int64(chunkIndex) * chunkSize
		if offset >= MaxUploadBytes {
			return UploadChunkResult{}, newError(CodePayloadTooLarge, "chunkIndex is beyond the 5,000,000,000 byte attachment limit", nil)
		}
		maxSize = chunkSize
		if remaining := MaxUploadBytes - offset; remaining < maxSize {
			maxSize = remaining
		}
		for _, rec := range h.state.Chunks {
			if rec.Size < chunkSize {
				impliedEnd := int64(rec.Index)*chunkSize + rec.Size
				if int64(chunkIndex)*chunkSize >= impliedEnd {
					return UploadChunkResult{}, newError(CodePayloadTooLarge, "chunkIndex is beyond the implied final chunk", nil)
				}
			}
		}
	}

	chunksDir := e.chunksDir(h.state.UploadSessionID)
	if err := os.MkdirAll(chunksDir, 0o700); err != nil {
		return UploadChunkResult{}, newError(CodeInternalError, "prepare chunk directory", err)
	}
	partPath := e.chunkPartPath(h.state.UploadSessionID, chunkIndex)
	part, err := os.OpenFile(partPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return UploadChunkResult{}, newError(CodeInternalError, "create chunk temporary file", err)
	}
	cleanupPart := func() {
		_ = part.Close()
		_ = os.Remove(partPath)
	}
	hasher := sha256.New()
	buf := make([]byte, copyBufSize)
	var written int64
	// Capture the leading bytes of chunk 0 so the binary signature can be
	// validated before the chunk is committed.
	var probe []byte
	if chunkIndex == MinChunkIndex && e.contentValidator != nil {
		probe = make([]byte, 0, maxSignatureProbeBytes)
	}
	for {
		if err := ctx.Err(); err != nil {
			cleanupPart()
			return UploadChunkResult{}, newError(CodeInternalError, "chunk upload canceled", err)
		}
		n, rerr := body.Read(buf)
		if n > 0 {
			if written+int64(n) > maxSize {
				cleanupPart()
				return UploadChunkResult{}, newError(CodePayloadTooLarge, "chunk body exceeds the allowed chunk size for this index", nil)
			}
			if _, werr := part.Write(buf[:n]); werr != nil {
				cleanupPart()
				return UploadChunkResult{}, newError(CodeInternalError, "write chunk temporary file", werr)
			}
			_, _ = hasher.Write(buf[:n])
			if probe != nil && len(probe) < maxSignatureProbeBytes {
				take := n
				if need := maxSignatureProbeBytes - len(probe); take > need {
					take = need
				}
				probe = append(probe, buf[:take]...)
			}
			written += int64(n)
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			cleanupPart()
			return UploadChunkResult{}, newError(CodeInternalError, "read chunk body", rerr)
		}
	}
	if err := part.Close(); err != nil {
		_ = os.Remove(partPath)
		return UploadChunkResult{}, newError(CodeInternalError, "close chunk temporary file", err)
	}
	if written == 0 {
		_ = os.Remove(partPath)
		return UploadChunkResult{}, newError(CodeValidationError, "chunk body must not be empty", nil)
	}
	if h.state.TotalBytes != nil {
		offset := int64(chunkIndex) * chunkSize
		expected := *h.state.TotalBytes - offset
		if expected > chunkSize {
			expected = chunkSize
		}
		if written != expected {
			_ = os.Remove(partPath)
			return UploadChunkResult{}, newError(CodeValidationError, "chunk size does not match the size required by session totalBytes", nil)
		}
	}
	computed := hex.EncodeToString(hasher.Sum(nil))
	if computed != clientSHA256 {
		_ = os.Remove(partPath)
		return UploadChunkResult{}, newError(CodeConflict, "chunk sha256 does not match X-Chunk-Sha256", nil)
	}
	if probe != nil {
		if err := e.validateContent(h.state.MimeType, probe); err != nil {
			_ = os.Remove(partPath)
			return UploadChunkResult{}, err
		}
	}

	if h.state.TotalBytes == nil {
		// A shorter chunk is only valid as the final chunk. It implies the end
		// of the file without changing the client-declared totalBytes (which
		// stays null until completion supplies it).
		if written < chunkSize {
			candidate := int64(chunkIndex)*chunkSize + written
			for _, rec := range h.state.Chunks {
				if rec.Size < chunkSize {
					_ = os.Remove(partPath)
					return UploadChunkResult{}, newError(CodeConflict, "only the final chunk may be shorter than chunkSize", nil)
				}
				if int64(rec.Index)*chunkSize >= candidate {
					_ = os.Remove(partPath)
					return UploadChunkResult{}, newError(CodeConflict, "an existing chunk lies beyond the implied final chunk", nil)
				}
			}
		} else {
			for _, rec := range h.state.Chunks {
				if rec.Size < chunkSize {
					impliedEnd := int64(rec.Index)*chunkSize + rec.Size
					if int64(chunkIndex)*chunkSize+written > impliedEnd {
						_ = os.Remove(partPath)
						return UploadChunkResult{}, newError(CodePayloadTooLarge, "chunk exceeds the implied final chunk", nil)
					}
				}
			}
		}
	}

	old := cloneState(h.state)
	h.state.Chunks = append(h.state.Chunks, chunkRecord{Index: chunkIndex, Size: written, SHA256Hex: computed})
	sort.Slice(h.state.Chunks, func(i, j int) bool { return h.state.Chunks[i].Index < h.state.Chunks[j].Index })
	h.state.UploadedBytes += written
	h.state.UpdatedAt = formatTime(now)

	finalPath := e.chunkPath(h.state.UploadSessionID, chunkIndex)
	if err := os.Rename(partPath, finalPath); err != nil {
		_ = os.Remove(partPath)
		h.state = old
		return UploadChunkResult{}, newError(CodeInternalError, "finalize chunk file", err)
	}
	if err := e.persistSession(h); err != nil {
		_ = os.Remove(finalPath)
		h.state = old
		return UploadChunkResult{}, newError(CodeInternalError, "persist upload session progress", err)
	}
	return UploadChunkResult{
		ChunkIndex:     chunkIndex,
		ChunkSizeBytes: written,
		UploadedBytes:  h.state.UploadedBytes,
	}, nil
}

// Complete verifies the declared total size and layout, re-checks quota,
// computes the full-file SHA-256 by streaming the temporary chunks in order
// into a staging file, and atomically renames the staging file into the
// attachment object store. On any failure the session stays active and no
// partial attachment metadata is exposed. Completing an already completed
// session with the same parameters is idempotent and returns the stored result.
func (e *Engine) Complete(ctx context.Context, sessionID string, req CompleteRequest) (UploadCompleteResult, error) {
	ctx = nonNilContext(ctx)
	if err := ctx.Err(); err != nil {
		return UploadCompleteResult{}, newError(CodeInternalError, "request canceled", err)
	}
	h := e.sessionHandleFor(sessionID)
	if h == nil {
		return UploadCompleteResult{}, newError(CodeNotFound, "upload session not found", nil)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := e.checkAuthorize(ctx, AccessRequest{
		Operation:       OpComplete,
		UploadSessionID: h.state.UploadSessionID,
		ServerID:        h.state.ServerID,
		ChannelID:       h.state.ChannelID,
		UploaderID:      h.state.UploaderID,
		ChunkIndex:      -1,
		Filename:        h.state.Filename,
		MimeType:        h.state.MimeType,
	}); err != nil {
		return UploadCompleteResult{}, err
	}
	now := e.now()
	if e.expireIfDue(ctx, h, now) {
		return UploadCompleteResult{}, newError(CodeExpired, "upload session expired", nil)
	}
	return e.completeLocked(ctx, h, req, now)
}

func (e *Engine) completeLocked(ctx context.Context, h *sessionHandle, req CompleteRequest, now time.Time) (UploadCompleteResult, error) {
	st := &h.state
	switch st.Status {
	case StatusActive:
	case StatusCompleted:
		return completedResultForRetry(st, req)
	case StatusAborted:
		return UploadCompleteResult{}, newError(CodeConflict, "upload session was aborted", nil)
	case StatusExpired:
		return UploadCompleteResult{}, newError(CodeExpired, "upload session expired", nil)
	default:
		return UploadCompleteResult{}, newError(CodeConflict, "upload session is not active", nil)
	}

	if !validSHA256Hex(req.SHA256Hex) {
		return UploadCompleteResult{}, newError(CodeValidationError, "sha256Hex must be 64 lowercase hex characters", nil)
	}
	if st.SHA256Hex != "" && req.SHA256Hex != st.SHA256Hex {
		return UploadCompleteResult{}, newError(CodePreconditionFailed, "sha256Hex does not match the value declared at session creation", nil)
	}
	var total int64
	if req.TotalBytes == nil {
		if st.TotalBytes == nil {
			return UploadCompleteResult{}, newError(CodeValidationError, "totalBytes is required at completion when it was unknown at creation", nil)
		}
		total = *st.TotalBytes
	} else {
		total = *req.TotalBytes
		if total < 0 {
			return UploadCompleteResult{}, newError(CodeValidationError, "totalBytes must not be negative", nil)
		}
		if total > MaxUploadBytes {
			return UploadCompleteResult{}, newError(CodePayloadTooLarge, "totalBytes exceeds 5,000,000,000 bytes", nil)
		}
		if st.TotalBytes != nil && total != *st.TotalBytes {
			return UploadCompleteResult{}, newError(CodePreconditionFailed, "totalBytes does not match the value declared at session creation", nil)
		}
	}
	if req.Filename != "" && req.Filename != st.Filename {
		return UploadCompleteResult{}, newError(CodePreconditionFailed, "filename does not match the session filename", nil)
	}
	if req.MimeType != "" && req.MimeType != st.MimeType {
		return UploadCompleteResult{}, newError(CodePreconditionFailed, "mimeType does not match the session mimeType", nil)
	}

	chunkSize := st.ChunkSize
	var expectedCount int
	if total > 0 {
		expected64 := (total + chunkSize - 1) / chunkSize
		if expected64 > MaxChunkCount {
			return UploadCompleteResult{}, newError(CodePayloadTooLarge, "totalBytes requires more than 597 chunks at this chunkSize", nil)
		}
		expectedCount = int(expected64)
	}
	if st.UploadedBytes != total || len(st.Chunks) != expectedCount {
		return UploadCompleteResult{}, newError(CodePreconditionFailed, "uploaded bytes do not cover the declared totalBytes", nil)
	}
	for i, rec := range st.Chunks {
		if rec.Index != i || rec.Size <= 0 || rec.Size > chunkSize {
			return UploadCompleteResult{}, newError(CodePreconditionFailed, "uploaded chunk layout does not match the declared totalBytes", nil)
		}
		want := chunkSize
		if i == expectedCount-1 {
			want = total - int64(i)*chunkSize
		}
		if rec.Size != want {
			return UploadCompleteResult{}, newError(CodePreconditionFailed, "uploaded chunk sizes do not match the declared totalBytes", nil)
		}
	}
	if err := e.validateCompletedContent(st.UploadSessionID, st.MimeType, total); err != nil {
		return UploadCompleteResult{}, err
	}

	totalCopy := total
	if err := e.checkQuota(ctx, QuotaRequest{
		ServerID:        st.ServerID,
		ChannelID:       st.ChannelID,
		UploaderID:      st.UploaderID,
		UploadSessionID: st.UploadSessionID,
		AdditionalBytes: 0,
		TotalBytes:      &totalCopy,
	}); err != nil {
		return UploadCompleteResult{}, err
	}

	// Assemble the committed object from the verified chunks in index order,
	// hashing and copying with a fixed buffer. The staging file lives in the
	// same session directory on the same volume, so the final os.Rename into
	// the object store is atomic.
	staging := e.stagingPath(st.UploadSessionID)
	out, err := os.OpenFile(staging, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o600)
	if err != nil {
		return UploadCompleteResult{}, newError(CodeInternalError, "create commit staging file", err)
	}
	cleanupStaging := func() {
		_ = out.Close()
		_ = os.Remove(staging)
	}
	hasher := sha256.New()
	buf := make([]byte, copyBufSize)
	var totalRead int64
	for _, rec := range st.Chunks {
		if err := ctx.Err(); err != nil {
			cleanupStaging()
			return UploadCompleteResult{}, newError(CodeInternalError, "completion canceled", err)
		}
		chunkFile, err := os.Open(e.chunkPath(st.UploadSessionID, rec.Index))
		if err != nil {
			cleanupStaging()
			return UploadCompleteResult{}, newError(CodeInternalError, "open temporary chunk", err)
		}
		var readForChunk int64
		for {
			n, rerr := chunkFile.Read(buf)
			if n > 0 {
				if _, werr := out.Write(buf[:n]); werr != nil {
					_ = chunkFile.Close()
					cleanupStaging()
					return UploadCompleteResult{}, newError(CodeInternalError, "write commit staging file", werr)
				}
				_, _ = hasher.Write(buf[:n])
				readForChunk += int64(n)
				totalRead += int64(n)
			}
			if rerr == io.EOF {
				break
			}
			if rerr != nil {
				_ = chunkFile.Close()
				cleanupStaging()
				return UploadCompleteResult{}, newError(CodeInternalError, "read temporary chunk", rerr)
			}
		}
		_ = chunkFile.Close()
		if readForChunk != rec.Size {
			cleanupStaging()
			return UploadCompleteResult{}, newError(CodeInternalError, "temporary chunk size does not match recorded metadata", nil)
		}
	}
	if err := out.Sync(); err != nil {
		cleanupStaging()
		return UploadCompleteResult{}, newError(CodeInternalError, "sync commit staging file", err)
	}
	if err := out.Close(); err != nil {
		_ = os.Remove(staging)
		return UploadCompleteResult{}, newError(CodeInternalError, "close commit staging file", err)
	}
	if totalRead != total {
		_ = os.Remove(staging)
		return UploadCompleteResult{}, newError(CodeInternalError, "assembled size does not match totalBytes", nil)
	}
	gotHash := hex.EncodeToString(hasher.Sum(nil))
	if gotHash != req.SHA256Hex {
		_ = os.Remove(staging)
		return UploadCompleteResult{}, newError(CodePreconditionFailed, "full-file sha256 does not match the declared sha256Hex", nil)
	}

	attachmentID, err := newUUIDv7(now)
	if err != nil {
		_ = os.Remove(staging)
		return UploadCompleteResult{}, newError(CodeInternalError, "generate attachment id", err)
	}
	objectPath := e.objectPath(attachmentID)
	if err := os.Rename(staging, objectPath); err != nil {
		_ = os.Remove(staging)
		return UploadCompleteResult{}, newError(CodeInternalError, "commit attachment object", err)
	}
	record := attachmentRecord{
		FormatVersion: formatVersion,
		AttachmentID:  attachmentID,
		ServerID:      st.ServerID,
		ChannelID:     st.ChannelID,
		UploaderID:    st.UploaderID,
		Filename:      st.Filename,
		StorageName:   st.StorageName,
		MimeType:      st.MimeType,
		SizeBytes:     total,
		SHA256Hex:     gotHash,
		StorageKey:    "objects/" + attachmentID,
		CreatedAt:     formatTime(now),
	}
	if err := e.persistAttachment(record); err != nil {
		_ = os.Remove(objectPath)
		return UploadCompleteResult{}, newError(CodeInternalError, "persist attachment metadata", err)
	}
	old := cloneState(*st)
	st.Status = StatusCompleted
	st.TotalBytes = &totalCopy
	st.SHA256Hex = gotHash
	st.AttachmentID = attachmentID
	st.CommittedAt = formatTime(now)
	st.UpdatedAt = formatTime(now)
	st.ReservedBytes = 0
	if err := e.persistSession(h); err != nil {
		*st = old
		_ = os.Remove(objectPath)
		_ = os.Remove(e.metadataPath(attachmentID))
		return UploadCompleteResult{}, newError(CodeInternalError, "persist completed upload session", err)
	}
	e.mu.Lock()
	e.attachments[attachmentID] = &attachmentHandle{record: record}
	e.mu.Unlock()
	_ = os.RemoveAll(e.chunksDir(st.UploadSessionID))
	_ = os.Remove(staging)
	// Shrink a worst-case (unknown total) reservation to the committed size so
	// the quota callback does not leak the difference until deletion.
	if old.ReservedBytes > total {
		e.releaseQuota(ctx, QuotaRelease{
			ServerID:        st.ServerID,
			ChannelID:       st.ChannelID,
			UploaderID:      st.UploaderID,
			UploadSessionID: st.UploadSessionID,
			AttachmentID:    attachmentID,
			Bytes:           old.ReservedBytes - total,
			Reason:          ReleaseReasonCompleted,
		})
	}
	return UploadCompleteResult{
		AttachmentID: attachmentID,
		SizeBytes:    total,
		SHA256Hex:    gotHash,
		MimeType:     st.MimeType,
		Filename:     st.Filename,
		CommittedAt:  st.CommittedAt,
	}, nil
}

func completedResultForRetry(st *sessionState, req CompleteRequest) (UploadCompleteResult, error) {
	if st.TotalBytes == nil || st.AttachmentID == "" || st.CommittedAt == "" || !validSHA256Hex(st.SHA256Hex) {
		return UploadCompleteResult{}, newError(CodeInternalError, "completed session is missing commit metadata", nil)
	}
	total := *st.TotalBytes
	if req.TotalBytes != nil && *req.TotalBytes != total {
		return UploadCompleteResult{}, newError(CodeConflict, "upload session was already completed with a different totalBytes", nil)
	}
	if req.SHA256Hex != "" && req.SHA256Hex != st.SHA256Hex {
		return UploadCompleteResult{}, newError(CodeConflict, "upload session was already completed with a different sha256Hex", nil)
	}
	if req.Filename != "" && req.Filename != st.Filename {
		return UploadCompleteResult{}, newError(CodeConflict, "upload session was already completed with a different filename", nil)
	}
	if req.MimeType != "" && req.MimeType != st.MimeType {
		return UploadCompleteResult{}, newError(CodeConflict, "upload session was already completed with a different mimeType", nil)
	}
	return UploadCompleteResult{
		AttachmentID: st.AttachmentID,
		SizeBytes:    total,
		SHA256Hex:    st.SHA256Hex,
		MimeType:     st.MimeType,
		Filename:     st.Filename,
		CommittedAt:  st.CommittedAt,
	}, nil
}

// Abort cancels an active upload session, deleting temporary chunks and
// releasing its reserved quota. Aborting an already aborted session is an
// idempotent success; aborting a completed session is a conflict and an expired
// session returns expired.
func (e *Engine) Abort(ctx context.Context, sessionID string) error {
	ctx = nonNilContext(ctx)
	if err := ctx.Err(); err != nil {
		return newError(CodeInternalError, "request canceled", err)
	}
	h := e.sessionHandleFor(sessionID)
	if h == nil {
		return newError(CodeNotFound, "upload session not found", nil)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := e.checkAuthorize(ctx, AccessRequest{
		Operation:       OpAbort,
		UploadSessionID: h.state.UploadSessionID,
		ServerID:        h.state.ServerID,
		ChannelID:       h.state.ChannelID,
		UploaderID:      h.state.UploaderID,
		ChunkIndex:      -1,
		Filename:        h.state.Filename,
		MimeType:        h.state.MimeType,
	}); err != nil {
		return err
	}
	now := e.now()
	if e.expireIfDue(ctx, h, now) {
		return newError(CodeExpired, "upload session expired", nil)
	}
	switch h.state.Status {
	case StatusAborted:
		return nil
	case StatusCompleted:
		return newError(CodeConflict, "upload session already completed", nil)
	case StatusActive:
		old := cloneState(h.state)
		h.state.Status = StatusAborted
		h.state.UpdatedAt = formatTime(now)
		h.state.Chunks = make([]chunkRecord, 0)
		h.state.UploadedBytes = 0
		h.state.ReservedBytes = 0
		if err := e.persistSession(h); err != nil {
			h.state = old
			return newError(CodeInternalError, "persist aborted upload session", err)
		}
		if err := os.RemoveAll(e.chunksDir(h.state.UploadSessionID)); err != nil {
			return newError(CodeInternalError, "remove upload session temporary files", err)
		}
		_ = os.Remove(e.stagingPath(h.state.UploadSessionID))
		e.releaseQuota(ctx, QuotaRelease{
			ServerID:        old.ServerID,
			ChannelID:       old.ChannelID,
			UploaderID:      old.UploaderID,
			UploadSessionID: old.UploadSessionID,
			Bytes:           old.ReservedBytes,
			Reason:          ReleaseReasonAborted,
		})
		return nil
	default:
		return newError(CodeExpired, "upload session expired", nil)
	}
}

// CleanupExpired scans all loaded sessions and transitions overdue active
// sessions to expired, deleting temporary chunks and releasing quota. It also
// sweeps leftover temporary files for sessions that are no longer active. The
// returned count is the number of sessions transitioned by this call.
func (e *Engine) CleanupExpired(ctx context.Context) (int, error) {
	ctx = nonNilContext(ctx)
	e.mu.RLock()
	handles := make([]*sessionHandle, 0, len(e.sessions))
	for _, h := range e.sessions {
		handles = append(handles, h)
	}
	e.mu.RUnlock()
	now := e.now()
	cleaned := 0
	for _, h := range handles {
		if err := ctx.Err(); err != nil {
			return cleaned, newError(CodeInternalError, "cleanup canceled", err)
		}
		h.mu.Lock()
		if h.state.Status == StatusActive && !now.Before(h.expiresAt) {
			if e.expireIfDue(ctx, h, now) {
				cleaned++
			}
		} else if h.state.Status != StatusActive {
			_ = os.RemoveAll(e.chunksDir(h.state.UploadSessionID))
			_ = os.Remove(e.stagingPath(h.state.UploadSessionID))
		}
		h.mu.Unlock()
	}
	return cleaned, nil
}
