package hostdata

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"unicode/utf8"

	"github.com/zfsn114514/ZF-voice/server/internal/bandwidth"
	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

// createUploadSessionRequest mirrors CreateUploadSessionRequest in
// docs/contracts/schemas/requests.json: all four fields are required and
// non-null. Pointers distinguish a missing field from its zero value.
type createUploadSessionRequest struct {
	Filename   *string `json:"filename"`
	MimeType   *string `json:"mimeType"`
	TotalBytes *int64  `json:"totalBytes"`
	SHA256Hex  *string `json:"sha256Hex"`
}

// completeUploadRequest mirrors CompleteUploadRequest in
// docs/contracts/schemas/requests.json: all four fields are required.
type completeUploadRequest struct {
	TotalBytes *int64  `json:"totalBytes"`
	SHA256Hex  *string `json:"sha256Hex"`
	Filename   *string `json:"filename"`
	MimeType   *string `json:"mimeType"`
}

func (h *handler) handleCreateUploadSession(w http.ResponseWriter, r *http.Request, reqID string) {
	claims, herr := h.authorizeUploadRequest(r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	if !h.enforceUploadRateLimit(w, reqID, claims) {
		return
	}
	idemKey, herr := requireIdempotencyKey(r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	raw, herr := readLimitedBody(w, r, h.maxRequestBytes)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	h.runIdempotent(w, r, reqID, idempotencyScopeCreate, "", claims, idemKey, raw, func() (int, []byte, *httpError) {
		filename, mimeType, totalBytes, sha256Hex, herr := parseCreateUploadSessionRequest(raw)
		if herr != nil {
			return 0, nil, herr
		}
		if totalBytes > claims.MaxBytes {
			return 0, nil, &httpError{Code: "payload_too_large", Message: "Requested upload exceeds the upload token maxBytes limit"}
		}
		session, err := h.engine.CreateSession(r.Context(), filetransfer.CreateRequest{
			ServerID:   claims.ServerID,
			ChannelID:  claims.ChannelID,
			UploaderID: claims.UserID,
			Filename:   filename,
			MimeType:   mimeType,
			TotalBytes: &totalBytes,
			SHA256Hex:  sha256Hex,
			ChunkSize:  claims.ChunkSize,
			TTL:        h.sessionTTL,
		})
		if err != nil {
			return 0, nil, engineError(err)
		}
		body, err := json.Marshal(session)
		if err != nil {
			return 0, nil, internalError()
		}
		return http.StatusCreated, body, nil
	})
}

func parseCreateUploadSessionRequest(raw []byte) (filename, mimeType string, totalBytes int64, sha256Hex string, herr *httpError) {
	var req createUploadSessionRequest
	if herr := decodeJSONObject(raw, &req); herr != nil {
		return "", "", 0, "", herr
	}
	filename, herr = requireJSONFilename(req.Filename, "body.filename")
	if herr != nil {
		return "", "", 0, "", herr
	}
	mimeType, herr = requireJSONMimeType(req.MimeType, "body.mimeType")
	if herr != nil {
		return "", "", 0, "", herr
	}
	totalBytes, herr = requireJSONInt64(req.TotalBytes, "body.totalBytes")
	if herr != nil {
		return "", "", 0, "", herr
	}
	sha256Hex, herr = requireJSONSHA256(req.SHA256Hex)
	if herr != nil {
		return "", "", 0, "", herr
	}
	return filename, mimeType, totalBytes, sha256Hex, nil
}

func (h *handler) handleGetUploadSession(w http.ResponseWriter, r *http.Request, reqID, sessionID string) {
	claims, herr := h.authorizeUploadRequest(r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	if !h.enforceUploadRateLimit(w, reqID, claims) {
		return
	}
	if herr := validatePathUUID(sessionID, "path.uploadSessionId"); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	session, herr := h.ownedUploadSession(r.Context(), sessionID, claims)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	writeJSONValue(w, reqID, http.StatusOK, session)
}

func (h *handler) handleWriteChunk(w http.ResponseWriter, r *http.Request, reqID, sessionID, indexText string) {
	claims, herr := h.authorizeUploadRequest(r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	// Reject over-quota requests before validating the body or touching the
	// engine so a 429 never reads chunk bytes or changes session progress.
	if !h.enforceUploadRateLimit(w, reqID, claims) {
		return
	}
	if herr := validatePathUUID(sessionID, "path.uploadSessionId"); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	chunkIndex, herr := parseChunkIndex(indexText)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	chunkSHA256, herr := requireChunkSHA256Header(r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	session, herr := h.ownedUploadSession(r.Context(), sessionID, claims)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	// Early rejection from Content-Length; the stream is still bounded so a
	// missing or lying header cannot make the engine buffer or write more than
	// one chunk.
	if r.ContentLength > session.ChunkSize {
		writeHTTPError(w, reqID, &httpError{Code: "payload_too_large", Message: "Chunk body exceeds the session chunkSize limit"})
		return
	}
	var body io.Reader
	if r.Body != nil {
		body = http.MaxBytesReader(w, r.Body, session.ChunkSize+1)
		// Pace the chunk body through the shared upload bucket. The reader
		// waits for tokens before handing bytes to the engine, so a slow
		// link applies backpressure to the client instead of buffering.
		body = bandwidth.NewReader(r.Context(), body, h.uploadBandwidth)
	}
	result, err := h.engine.WriteChunk(r.Context(), sessionID, chunkIndex, chunkSHA256, body)
	if err != nil {
		writeHTTPError(w, reqID, engineError(err))
		return
	}
	writeJSONValue(w, reqID, http.StatusOK, result)
}

func parseChunkIndex(text string) (int, *httpError) {
	if !chunkIndexPattern.MatchString(text) {
		return 0, validationError("path.chunkIndex", "must be a non-negative integer")
	}
	value, err := strconv.ParseInt(text, 10, 64)
	if err != nil || value < 0 || value > filetransfer.MaxChunkIndex {
		return 0, &httpError{Code: "payload_too_large", Message: "chunkIndex exceeds the maximum supported index 596"}
	}
	return int(value), nil
}

func requireChunkSHA256Header(r *http.Request) (string, *httpError) {
	values := r.Header.Values(headerChunkSHA256)
	if len(values) == 0 {
		return "", validationError("header.X-Chunk-Sha256", "is required")
	}
	if len(values) != 1 {
		return "", validationError("header.X-Chunk-Sha256", "must be a single header value")
	}
	if !sha256HexPattern.MatchString(values[0]) {
		return "", validationError("header.X-Chunk-Sha256", "must be 64 lowercase hex characters")
	}
	return values[0], nil
}

func (h *handler) handleCompleteUpload(w http.ResponseWriter, r *http.Request, reqID, sessionID string) {
	claims, herr := h.authorizeUploadRequest(r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	if !h.enforceUploadRateLimit(w, reqID, claims) {
		return
	}
	idemKey, herr := requireIdempotencyKey(r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	if herr := validatePathUUID(sessionID, "path.uploadSessionId"); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	// Confirm existence and ownership before consuming the body so an
	// unauthorized caller learns nothing about completion prerequisites.
	if _, herr := h.ownedUploadSession(r.Context(), sessionID, claims); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	raw, herr := readLimitedBody(w, r, h.maxRequestBytes)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	h.runIdempotent(w, r, reqID, idempotencyScopeComplete, sessionID, claims, idemKey, raw, func() (int, []byte, *httpError) {
		totalBytes, sha256Hex, filename, mimeType, herr := parseCompleteUploadRequest(raw)
		if herr != nil {
			return 0, nil, herr
		}
		if totalBytes > claims.MaxBytes {
			return 0, nil, &httpError{Code: "payload_too_large", Message: "Requested upload exceeds the upload token maxBytes limit"}
		}
		result, err := h.engine.Complete(r.Context(), sessionID, filetransfer.CompleteRequest{
			TotalBytes: &totalBytes,
			SHA256Hex:  sha256Hex,
			Filename:   filename,
			MimeType:   mimeType,
		})
		if err != nil {
			return 0, nil, engineError(err)
		}
		body, err := json.Marshal(result)
		if err != nil {
			return 0, nil, internalError()
		}
		return http.StatusOK, body, nil
	})
}

func parseCompleteUploadRequest(raw []byte) (totalBytes int64, sha256Hex, filename, mimeType string, herr *httpError) {
	var req completeUploadRequest
	if herr := decodeJSONObject(raw, &req); herr != nil {
		return 0, "", "", "", herr
	}
	totalBytes, herr = requireJSONInt64(req.TotalBytes, "body.totalBytes")
	if herr != nil {
		return 0, "", "", "", herr
	}
	sha256Hex, herr = requireJSONSHA256(req.SHA256Hex)
	if herr != nil {
		return 0, "", "", "", herr
	}
	filename, herr = requireJSONFilename(req.Filename, "body.filename")
	if herr != nil {
		return 0, "", "", "", herr
	}
	mimeType, herr = requireJSONMimeType(req.MimeType, "body.mimeType")
	if herr != nil {
		return 0, "", "", "", herr
	}
	return totalBytes, sha256Hex, filename, mimeType, nil
}

func (h *handler) handleAbortUploadSession(w http.ResponseWriter, r *http.Request, reqID, sessionID string) {
	claims, herr := h.authorizeUploadRequest(r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	if !h.enforceUploadRateLimit(w, reqID, claims) {
		return
	}
	if herr := validatePathUUID(sessionID, "path.uploadSessionId"); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	if _, herr := h.ownedUploadSession(r.Context(), sessionID, claims); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	if err := h.engine.Abort(r.Context(), sessionID); err != nil {
		writeHTTPError(w, reqID, engineError(err))
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// ownedUploadSession loads the session through the engine (so authorization
// and expiry re-checks run) and verifies that it belongs to the token's
// server, channel and user. Those three values are immutable on a session.
func (h *handler) ownedUploadSession(ctx context.Context, sessionID string, claims uploadClaims) (filetransfer.UploadSession, *httpError) {
	session, err := h.engine.GetSession(ctx, sessionID)
	if err != nil {
		return filetransfer.UploadSession{}, engineError(err)
	}
	if session.ServerID != claims.ServerID || session.ChannelID != claims.ChannelID || session.UploaderID != claims.UserID {
		return filetransfer.UploadSession{}, forbiddenError()
	}
	return session, nil
}

func requireJSONString(value *string, field string) (string, *httpError) {
	if value == nil {
		return "", validationError(field, "is required")
	}
	if *value == "" {
		return "", validationError(field, "must be at least 1 character")
	}
	return *value, nil
}

func requireJSONFilename(value *string, field string) (string, *httpError) {
	name, herr := requireJSONString(value, field)
	if herr != nil {
		return "", herr
	}
	if utf8.RuneCountInString(name) > filetransfer.MaxFilenameLength {
		return "", validationError(field, "must be at most 255 characters")
	}
	return name, nil
}

func requireJSONMimeType(value *string, field string) (string, *httpError) {
	mimeType, herr := requireJSONString(value, field)
	if herr != nil {
		return "", herr
	}
	if len(mimeType) > 255 || !mimeTypePattern.MatchString(mimeType) {
		return "", validationError(field, "has an invalid format")
	}
	return mimeType, nil
}

func requireJSONInt64(value *int64, field string) (int64, *httpError) {
	if value == nil {
		return 0, validationError(field, "is required")
	}
	return *value, nil
}

func requireJSONSHA256(value *string) (string, *httpError) {
	if value == nil {
		return "", validationError("body.sha256Hex", "is required")
	}
	if !sha256HexPattern.MatchString(*value) {
		return "", validationError("body.sha256Hex", "must be 64 lowercase hex characters")
	}
	return *value, nil
}
