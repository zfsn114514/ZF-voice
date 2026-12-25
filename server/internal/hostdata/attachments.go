package hostdata

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"

	"github.com/zfsn114514/ZF-voice/server/internal/bandwidth"
	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

// AttachmentPolicy authorizes host-side attachment downloads and deletes.
//
// The frozen contract declares GET /v1/host/attachments/{attachmentId} as
// "authenticated-or-download-token" and DELETE as "uploader-or-admin" without
// fixing a token wire format. DownloadTokenPolicy is the built-in policy: it
// verifies Worker-issued tokens (HMAC-SHA256 with the shared upload-token
// secret) locally. Download tokens (`zfvoice-download-v1`) are embedded in
// Attachment.downloadUrl as the download_token query parameter and authorize
// GET only; delete tokens (`zfvoice-delete-v1`) are returned only to the
// uploader or a server owner/admin in the X-Attachment-Delete-Token response
// header of the metadata read and authorize DELETE only. host.Run installs
// the built-in policy by default when no custom policy is injected. Production
// wiring may inject another policy that validates a token or performs an
// authenticated channel-membership lookup, returning nil only when the
// operation is allowed.
// The returned AccessRequest is attached to the context passed to the engine so
// an optional filetransfer.AuthorizeFunc can inspect it through
// AccessRequestFromContext. The Authorization credential (from a single header
// or, for downloads only, the download_token query parameter; empty when
// absent or duplicated) is passed for the policy to authenticate.
//
// Returning an error denies the operation. A *PolicyError selects an explicit
// canonical error code; a *filetransfer.Error is mapped through its code; any
// other error fails closed as 403 forbidden. A nil AttachmentPolicy also fails
// closed with 403 forbidden.
type AttachmentPolicy interface {
	AuthorizeAttachment(ctx context.Context, op filetransfer.Operation, attachmentID, authorization string) (filetransfer.AccessRequest, error)
}

// PolicyError lets an AttachmentPolicy return a specific canonical contract
// error code (for example unauthorized, expired, not_found or
// service_unavailable). Unknown codes fail closed as 403 forbidden.
type PolicyError struct {
	Code    string
	Message string
}

// Error implements error with a short, redacted message.
func (e *PolicyError) Error() string {
	if e == nil {
		return ""
	}
	if e.Message != "" {
		return e.Code + ": " + e.Message
	}
	return e.Code
}

// NewPolicyError builds a *PolicyError. It never contains request data,
// credentials or internal error text.
func NewPolicyError(code, message string) *PolicyError {
	return &PolicyError{Code: code, Message: message}
}

type accessRequestContextKey struct{}

// WithAccessRequest returns a context carrying the AccessRequest returned by
// an AttachmentPolicy. Engine authorization callbacks can read it with
// AccessRequestFromContext.
func WithAccessRequest(ctx context.Context, req filetransfer.AccessRequest) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, accessRequestContextKey{}, req)
}

// AccessRequestFromContext returns the policy-authorized AccessRequest, when
// present.
func AccessRequestFromContext(ctx context.Context) (filetransfer.AccessRequest, bool) {
	if ctx == nil {
		return filetransfer.AccessRequest{}, false
	}
	req, ok := ctx.Value(accessRequestContextKey{}).(filetransfer.AccessRequest)
	return req, ok
}

func policyHTTPError(err error) *httpError {
	if err == nil {
		return nil
	}
	if code := filetransfer.CodeOf(err); code != "" {
		return engineError(err)
	}
	var pe *PolicyError
	if errors.As(err, &pe) && pe != nil {
		if _, known := errorStatuses[pe.Code]; known {
			if pe.Code == "internal_error" || pe.Code == "handler_error" {
				return internalError()
			}
			message := pe.Message
			if strings.TrimSpace(message) == "" {
				message = defaultErrorMessages[pe.Code]
			}
			return &httpError{Code: pe.Code, Message: message}
		}
		return forbiddenError()
	}
	return forbiddenError()
}

// authorizeAttachment invokes the injected AttachmentPolicy. A nil policy is a
// configuration gap and fails closed with 403 forbidden.
//
// Credentials reach the policy as an Authorization value: either a single
// Authorization header or, for downloads only, a Worker-issued download_token
// query parameter (the token embedded in Attachment.downloadUrl). Delete
// tokens are sent only via Authorization: Bearer. Supplying both mechanisms
// at once is rejected with 400 bad_request so credential handling stays
// unambiguous; a download_token query parameter on a non-download operation
// is rejected with 400 bad_request as well.
func (h *handler) authorizeAttachment(ctx context.Context, op filetransfer.Operation, attachmentID string, r *http.Request) (context.Context, *httpError) {
	if h.policy == nil {
		return ctx, forbiddenError()
	}
	headerValues := r.Header.Values("Authorization")
	authorization := ""
	if len(headerValues) == 1 {
		authorization = headerValues[0]
	}
	if queryValues, present := r.URL.Query()["download_token"]; present {
		if op != filetransfer.OpDownload {
			return ctx, badRequest("download_token is only valid for downloads", "query.download_token")
		}
		if len(headerValues) > 0 {
			return ctx, badRequest("Provide either an Authorization header or a download_token query parameter", "query.download_token")
		}
		if len(queryValues) != 1 || queryValues[0] == "" {
			return ctx, badRequest("download_token must be a single non-empty value", "query.download_token")
		}
		token := queryValues[0]
		if len(token) > maxDownloadTokenLength || strings.ContainsAny(token, " \t\r\n") {
			return ctx, &httpError{Code: "unauthorized", Message: genericUnauthorizedMessage}
		}
		authorization = "Bearer " + token
	}
	access, err := h.policy.AuthorizeAttachment(ctx, op, attachmentID, authorization)
	if err != nil {
		return ctx, policyHTTPError(err)
	}
	return WithAccessRequest(ctx, access), nil
}

func (h *handler) handleDownloadAttachment(w http.ResponseWriter, r *http.Request, reqID, attachmentID string) {
	if herr := validatePathUUID(attachmentID, "path.attachmentId"); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	ctx, herr := h.authorizeAttachment(r.Context(), filetransfer.OpDownload, attachmentID, r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	access, _ := AccessRequestFromContext(ctx)
	if !h.enforceDownloadRateLimit(w, reqID, access) {
		return
	}
	// Multiple Range header fields are joined with "," exactly as
	// filetransfer.OpenDownload expects so multi-range requests are rejected.
	rangeHeader := strings.Join(r.Header.Values("Range"), ",")
	download, err := h.engine.OpenDownload(ctx, attachmentID, rangeHeader)
	if err != nil {
		herr := engineError(err)
		if herr.Code == "range_not_satisfiable" {
			w.Header().Set("Accept-Ranges", "bytes")
			if size, ok := h.attachmentSize(ctx, attachmentID); ok {
				w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", size))
			}
		}
		writeHTTPError(w, reqID, herr)
		return
	}
	defer func() { _ = download.Close() }()
	download.ApplyHeaders(w.Header())
	w.WriteHeader(download.Status)
	// Pace the response body through the shared download bucket. Waiting for
	// tokens before writing keeps memory bounded and lets a disconnect cancel
	// the wait through the request context.
	body := bandwidth.NewReader(r.Context(), download.Body, h.downloadBandwidth)
	_, _ = io.Copy(w, body)
}

// attachmentSize performs a best-effort metadata-only open to fill the
// Content-Range: bytes */<size> header on a 416 response. The engine has no
// dedicated metadata getter and OpenDownload is the only public lookup.
func (h *handler) attachmentSize(ctx context.Context, attachmentID string) (int64, bool) {
	download, err := h.engine.OpenDownload(ctx, attachmentID, "")
	if err != nil || download == nil {
		return 0, false
	}
	size := download.Attachment.SizeBytes
	_ = download.Close()
	return size, true
}

func (h *handler) handleDeleteAttachment(w http.ResponseWriter, r *http.Request, reqID, attachmentID string) {
	if herr := validatePathUUID(attachmentID, "path.attachmentId"); herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	ctx, herr := h.authorizeAttachment(r.Context(), filetransfer.OpDelete, attachmentID, r)
	if herr != nil {
		writeHTTPError(w, reqID, herr)
		return
	}
	access, _ := AccessRequestFromContext(ctx)
	if !h.enforceDownloadRateLimit(w, reqID, access) {
		return
	}
	if err := h.engine.DeleteAttachment(ctx, attachmentID); err != nil {
		writeHTTPError(w, reqID, engineError(err))
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
