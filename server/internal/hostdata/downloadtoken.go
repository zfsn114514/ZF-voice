package hostdata

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

const (
	downloadTokenType            = "zfvoice-download-v1"
	deleteTokenType              = "zfvoice-delete-v1"
	maxDownloadTokenLength       = 4096
	maxDownloadTokenPayloadBytes = 2048
	// maxDownloadTokenTTLSeconds bounds the lifetime accepted by the host.
	// The Worker issues 300 second tokens; the larger ceiling leaves room for
	// operator-side TTL tuning without accepting long-lived bearer URLs.
	maxDownloadTokenTTLSeconds = 900
)

// DownloadTokenClaims is the payload of the Worker-issued host attachment token
// (control-plane/worker/src/routes/uploads.js). The same claim shape is used
// for download tokens (`zfvoice-download-v1`, embedded in Attachment.downloadUrl
// as `download_token`) and delete tokens (`zfvoice-delete-v1`, returned in the
// `X-Attachment-Delete-Token` response header of the metadata read). Field
// names and JSON types must match the issuer exactly; unknown fields are
// rejected.
//
// Both token types are signed with the shared UPLOAD_TOKEN_SECRET and are
// bound to one attachment, one server/channel, the original uploader and the
// requesting user. The Worker re-authorizes channel access on every metadata
// read and only issues a delete token to the uploader or an owner/admin; the
// host verifies the token locally without calling the control plane.
type DownloadTokenClaims struct {
	Typ          string `json:"typ"`
	AttachmentID string `json:"attachmentId"`
	ServerID     string `json:"serverId"`
	ChannelID    string `json:"channelId"`
	UploaderID   string `json:"uploaderId"`
	UserID       string `json:"userId"`
	Iat          int64  `json:"iat"`
	Exp          int64  `json:"exp"`
	Jti          string `json:"jti"`
}

// DownloadTokenPolicyConfig configures the built-in attachment policy that
// verifies Worker-issued download tokens.
type DownloadTokenPolicyConfig struct {
	// Secret is the HMAC-SHA256 key shared with the control plane
	// (Worker env UPLOAD_TOKEN_SECRET). Required.
	Secret string
	// ServerID is the owner server this host is bound to. Tokens whose
	// serverId does not equal this UUIDv7 are rejected with 403 forbidden.
	// Required.
	ServerID string
	// Clock returns the current time; nil uses time.Now.
	Clock func() time.Time
	// ClockSkew is the allowed clock skew for a token's iat claim (zero uses a
	// 30 second default). exp is always enforced strictly, mirroring upload
	// token verification.
	ClockSkew time.Duration
}

// DownloadTokenPolicy verifies Worker-issued attachment tokens embedded in
// Attachment.downloadUrl as the download_token query parameter (or presented
// as Authorization: Bearer <token>). Download tokens (`zfvoice-download-v1`)
// authorize only downloads of the exact attachment bound into the token.
// Delete tokens (`zfvoice-delete-v1`, returned to the uploader or a server
// owner/admin in the X-Attachment-Delete-Token header) authorize only DELETE
// of the exact attachment bound into the token and can never be used for
// downloads. A token of the wrong type for the operation is rejected with 403.
type DownloadTokenPolicy struct {
	secret   string
	serverID string
	now      func() time.Time
	skew     time.Duration
}

// NewDownloadTokenPolicy builds the built-in download token policy. It rejects
// an empty secret or a non-UUIDv7 server binding instead of failing open.
func NewDownloadTokenPolicy(cfg DownloadTokenPolicyConfig) (*DownloadTokenPolicy, error) {
	if cfg.Secret == "" {
		return nil, errors.New("hostdata: download token policy requires a signing secret")
	}
	if !filetransfer.IsUUIDv7(cfg.ServerID) {
		return nil, errors.New("hostdata: download token policy ServerID must be a UUIDv7")
	}
	clock := cfg.Clock
	if clock == nil {
		clock = time.Now
	}
	skew := cfg.ClockSkew
	if skew <= 0 {
		skew = defaultTokenClockSkew
	}
	return &DownloadTokenPolicy{
		secret:   cfg.Secret,
		serverID: cfg.ServerID,
		now:      clock,
		skew:     skew,
	}, nil
}

// AuthorizeAttachment verifies the presented download or delete token and
// returns the AccessRequest dimensions used for rate limiting and engine
// callbacks. The requesting user is carried in UploaderID, matching the
// convention used by hostdata for the user rate-limit dimension (see
// enforceDownloadRateLimit).
func (p *DownloadTokenPolicy) AuthorizeAttachment(_ context.Context, op filetransfer.Operation, attachmentID, authorization string) (filetransfer.AccessRequest, error) {
	if p == nil || p.secret == "" {
		return filetransfer.AccessRequest{}, NewPolicyError("forbidden", "")
	}
	var requiredType string
	switch op {
	case filetransfer.OpDownload:
		requiredType = downloadTokenType
	case filetransfer.OpDelete:
		requiredType = deleteTokenType
	default:
		return filetransfer.AccessRequest{}, NewPolicyError("forbidden", "Attachment tokens only authorize downloads and deletes")
	}
	token, herr := parseBearerAuthorization(authorization)
	if herr != nil {
		return filetransfer.AccessRequest{}, NewPolicyError(herr.Code, herr.Message)
	}
	claims, herr := p.verify(token, p.now())
	if herr != nil {
		return filetransfer.AccessRequest{}, NewPolicyError(herr.Code, herr.Message)
	}
	if claims.AttachmentID != attachmentID {
		return filetransfer.AccessRequest{}, NewPolicyError("forbidden", "Attachment token is not valid for this attachment")
	}
	if claims.Typ != requiredType {
		return filetransfer.AccessRequest{}, NewPolicyError("forbidden", "Attachment token is not valid for this operation")
	}
	return filetransfer.AccessRequest{
		Operation:    op,
		AttachmentID: attachmentID,
		ServerID:     claims.ServerID,
		ChannelID:    claims.ChannelID,
		UploaderID:   claims.UserID,
	}, nil
}

// parseBearerAuthorization accepts exactly one "Bearer <token>" credential.
func parseBearerAuthorization(value string) (string, *httpError) {
	invalid := &httpError{Code: "unauthorized", Message: genericUnauthorizedMessage}
	header := strings.TrimSpace(value)
	if header == "" {
		return "", invalid
	}
	scheme, token, found := strings.Cut(header, " ")
	if !found || !strings.EqualFold(scheme, "Bearer") {
		return "", &httpError{Code: "unauthorized", Message: genericMalformedAuthMessage}
	}
	if token == "" || len(token) > maxDownloadTokenLength || strings.ContainsAny(token, " \t\r\n") {
		return "", &httpError{Code: "unauthorized", Message: genericMalformedAuthMessage}
	}
	return token, nil
}

// verify validates the signed token format:
//
//	base64url(payload JSON) "." base64url(HMAC-SHA256(secret, payloadPart))
//
// The HMAC is verified in constant time over the ASCII payload segment before
// the payload is decoded or parsed. The token payload is never logged.
func (p *DownloadTokenPolicy) verify(token string, now time.Time) (DownloadTokenClaims, *httpError) {
	invalid := &httpError{Code: "unauthorized", Message: "Invalid attachment token"}
	if token == "" || len(token) > maxDownloadTokenLength || strings.ContainsAny(token, " \t\r\n") {
		return DownloadTokenClaims{}, invalid
	}
	payloadPart, sigPart, found := strings.Cut(token, ".")
	if !found || payloadPart == "" || sigPart == "" || strings.Contains(sigPart, ".") {
		return DownloadTokenClaims{}, invalid
	}
	if len(payloadPart) > maxDownloadTokenPayloadBytes {
		return DownloadTokenClaims{}, invalid
	}

	sig, err := base64.RawURLEncoding.Strict().DecodeString(sigPart)
	if err != nil || len(sig) != sha256.Size {
		return DownloadTokenClaims{}, invalid
	}
	mac := hmac.New(sha256.New, []byte(p.secret))
	_, _ = mac.Write([]byte(payloadPart))
	expected := mac.Sum(nil)
	if subtle.ConstantTimeCompare(sig, expected) != 1 {
		return DownloadTokenClaims{}, invalid
	}

	payloadText, err := base64.RawURLEncoding.Strict().DecodeString(payloadPart)
	if err != nil || len(payloadText) == 0 || len(payloadText) > maxDownloadTokenPayloadBytes {
		return DownloadTokenClaims{}, invalid
	}
	var claims DownloadTokenClaims
	dec := json.NewDecoder(bytes.NewReader(payloadText))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&claims); err != nil {
		return DownloadTokenClaims{}, invalid
	}
	if err := dec.Decode(new(any)); err != io.EOF {
		return DownloadTokenClaims{}, invalid
	}

	if claims.Typ != downloadTokenType && claims.Typ != deleteTokenType {
		return DownloadTokenClaims{}, invalid
	}
	if !filetransfer.IsUUIDv7(claims.AttachmentID) || !filetransfer.IsUUIDv7(claims.ServerID) ||
		!filetransfer.IsUUIDv7(claims.ChannelID) || !filetransfer.IsUUIDv7(claims.UploaderID) ||
		!filetransfer.IsUUIDv7(claims.UserID) || !filetransfer.IsUUIDv7(claims.Jti) {
		return DownloadTokenClaims{}, invalid
	}
	if claims.ServerID != p.serverID {
		return DownloadTokenClaims{}, &httpError{Code: "forbidden", Message: "Attachment token is not valid for this server"}
	}
	if claims.Iat <= 0 || claims.Exp <= 0 || claims.Exp <= claims.Iat || claims.Exp-claims.Iat > maxDownloadTokenTTLSeconds {
		return DownloadTokenClaims{}, invalid
	}
	nowUnix := now.UTC().Unix()
	if claims.Exp <= nowUnix {
		return DownloadTokenClaims{}, &httpError{Code: "expired", Message: "Attachment token has expired"}
	}
	skewSeconds := int64(p.skew / time.Second)
	if skewSeconds < 0 {
		skewSeconds = 0
	}
	if claims.Iat > nowUnix+skewSeconds {
		return DownloadTokenClaims{}, &httpError{Code: "unauthorized", Message: "Attachment token is not yet valid"}
	}
	return claims, nil
}
