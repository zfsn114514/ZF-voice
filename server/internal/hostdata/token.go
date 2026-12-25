package hostdata

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

const (
	uploadTokenType            = "zfvoice-upload-v1"
	maxUploadTokenLength       = 4096
	maxUploadTokenPayloadBytes = 2048
)

// uploadClaims is the payload of the Worker-issued upload token
// (control-plane/worker/src/routes/uploads.js). Field names and JSON types
// must match the issuer exactly; unknown fields are rejected.
type uploadClaims struct {
	Typ       string `json:"typ"`
	ServerID  string `json:"serverId"`
	ChannelID string `json:"channelId"`
	UserID    string `json:"userId"`
	MaxBytes  int64  `json:"maxBytes"`
	ChunkSize int64  `json:"chunkSize"`
	Iat       int64  `json:"iat"`
	Exp       int64  `json:"exp"`
	Jti       string `json:"jti"`
}

// authorizeUploadRequest checks the shared secret, extracts a single Bearer
// header and verifies the upload token. When the secret is not configured the
// request fails closed with 503 before looking at credentials.
func (h *handler) authorizeUploadRequest(r *http.Request) (uploadClaims, *httpError) {
	if h.secret == "" {
		return uploadClaims{}, &httpError{Code: "service_unavailable", Message: uploadNotConfiguredMessage}
	}
	token, herr := extractBearerToken(r)
	if herr != nil {
		return uploadClaims{}, herr
	}
	return h.verifyUploadToken(token, h.now())
}

// extractBearerToken accepts only a single "Bearer <token>" Authorization
// header. Missing credentials are unauthorized; anything else malformed.
func extractBearerToken(r *http.Request) (string, *httpError) {
	values := r.Header.Values("Authorization")
	if len(values) == 0 {
		return "", &httpError{Code: "unauthorized", Message: genericUnauthorizedMessage}
	}
	if len(values) != 1 {
		return "", &httpError{Code: "unauthorized", Message: genericMalformedAuthMessage}
	}
	header := strings.TrimSpace(values[0])
	if header == "" {
		return "", &httpError{Code: "unauthorized", Message: genericUnauthorizedMessage}
	}
	scheme, token, found := strings.Cut(header, " ")
	if !found || !strings.EqualFold(scheme, "Bearer") {
		return "", &httpError{Code: "unauthorized", Message: genericMalformedAuthMessage}
	}
	if token == "" || len(token) > maxUploadTokenLength || strings.ContainsAny(token, " \t\r\n") {
		return "", &httpError{Code: "unauthorized", Message: genericMalformedAuthMessage}
	}
	return token, nil
}

// verifyUploadToken verifies the Worker token format:
//
//	base64url(payload JSON) "." base64url(HMAC-SHA256(secret, payloadPart))
//
// The HMAC is computed over the ASCII bytes of the payloadPart segment and
// compared in constant time before the payload is decoded or parsed. The token
// payload is never logged.
func (h *handler) verifyUploadToken(token string, now time.Time) (uploadClaims, *httpError) {
	invalid := &httpError{Code: "unauthorized", Message: "Invalid upload token"}
	if h.secret == "" {
		return uploadClaims{}, &httpError{Code: "service_unavailable", Message: uploadNotConfiguredMessage}
	}
	if token == "" || len(token) > maxUploadTokenLength || strings.ContainsAny(token, " \t\r\n") {
		return uploadClaims{}, invalid
	}
	payloadPart, sigPart, found := strings.Cut(token, ".")
	if !found || payloadPart == "" || sigPart == "" || strings.Contains(sigPart, ".") {
		return uploadClaims{}, invalid
	}
	if len(payloadPart) > maxUploadTokenPayloadBytes {
		return uploadClaims{}, invalid
	}

	sig, err := base64.RawURLEncoding.Strict().DecodeString(sigPart)
	if err != nil || len(sig) != sha256.Size {
		return uploadClaims{}, invalid
	}
	mac := hmac.New(sha256.New, []byte(h.secret))
	_, _ = mac.Write([]byte(payloadPart))
	expected := mac.Sum(nil)
	if subtle.ConstantTimeCompare(sig, expected) != 1 {
		return uploadClaims{}, invalid
	}

	payloadText, err := base64.RawURLEncoding.Strict().DecodeString(payloadPart)
	if err != nil || len(payloadText) == 0 || len(payloadText) > maxUploadTokenPayloadBytes {
		return uploadClaims{}, invalid
	}
	var claims uploadClaims
	dec := json.NewDecoder(bytes.NewReader(payloadText))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&claims); err != nil {
		return uploadClaims{}, invalid
	}
	if err := dec.Decode(new(any)); err != io.EOF {
		return uploadClaims{}, invalid
	}

	if claims.Typ != uploadTokenType {
		return uploadClaims{}, invalid
	}
	if !filetransfer.IsUUIDv7(claims.ServerID) || !filetransfer.IsUUIDv7(claims.ChannelID) ||
		!filetransfer.IsUUIDv7(claims.UserID) || !filetransfer.IsUUIDv7(claims.Jti) {
		return uploadClaims{}, invalid
	}
	if claims.ServerID != h.serverID {
		return uploadClaims{}, &httpError{Code: "forbidden", Message: "Upload token is not valid for this server"}
	}
	if claims.MaxBytes <= 0 || claims.MaxBytes > filetransfer.MaxUploadBytes {
		return uploadClaims{}, invalid
	}
	if claims.ChunkSize < filetransfer.MinChunkSize || claims.ChunkSize > filetransfer.MaxChunkSize {
		return uploadClaims{}, invalid
	}
	if claims.Iat <= 0 || claims.Exp <= 0 || claims.Exp <= claims.Iat || claims.Exp-claims.Iat > maxUploadTokenTTLSeconds {
		return uploadClaims{}, invalid
	}
	nowUnix := now.UTC().Unix()
	if claims.Exp <= nowUnix {
		return uploadClaims{}, &httpError{Code: "expired", Message: "Upload token has expired"}
	}
	skewSeconds := int64(h.tokenClockSkew / time.Second)
	if skewSeconds < 0 {
		skewSeconds = 0
	}
	if claims.Iat > nowUnix+skewSeconds {
		return uploadClaims{}, &httpError{Code: "unauthorized", Message: "Upload token is not yet valid"}
	}
	return claims, nil
}
