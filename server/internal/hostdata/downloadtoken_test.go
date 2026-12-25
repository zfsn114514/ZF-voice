package hostdata

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

const testDownloadTokenSecret = "test-download-secret-0123456789abcdef"

func testDownloadClaims(t *testing.T, mutate func(*DownloadTokenClaims)) DownloadTokenClaims {
	t.Helper()
	now := int64(1800000000)
	claims := DownloadTokenClaims{
		Typ:          downloadTokenType,
		AttachmentID: newTestUUID(t),
		ServerID:     testServerID,
		ChannelID:    testChannelID,
		UploaderID:   testUserID,
		UserID:       testOtherUserID,
		Iat:          now,
		Exp:          now + 300,
		Jti:          newTestUUID(t),
	}
	if mutate != nil {
		mutate(&claims)
	}
	return claims
}

// signDownloadClaims mirrors control-plane/worker/src/routes/uploads.js
// issueDownloadToken: base64url(JSON payload) + "." + base64url(HMAC-SHA256(
// secret, ASCII bytes of payloadPart)).
func signDownloadClaims(t *testing.T, secret string, claims DownloadTokenClaims) string {
	t.Helper()
	payload, err := json.Marshal(claims)
	if err != nil {
		t.Fatalf("marshal download claims: %v", err)
	}
	return signUploadPayload(secret, payload)
}

func testDownloadClock() *fakeClock {
	clock := newFakeClock()
	clock.Set(time.Unix(1800000000+10, 0).UTC())
	return clock
}

func TestNewDownloadTokenPolicyValidation(t *testing.T) {
	if _, err := NewDownloadTokenPolicy(DownloadTokenPolicyConfig{ServerID: testServerID}); err == nil {
		t.Fatal("empty secret must be rejected")
	}
	for _, id := range []string{"", "not-a-uuid", "019a0000-0000-4000-8000-000000000001"} {
		if _, err := NewDownloadTokenPolicy(DownloadTokenPolicyConfig{Secret: testDownloadTokenSecret, ServerID: id}); err == nil {
			t.Fatalf("serverID %q must be rejected", id)
		}
	}
	policy, err := NewDownloadTokenPolicy(DownloadTokenPolicyConfig{Secret: testDownloadTokenSecret, ServerID: testServerID})
	if err != nil {
		t.Fatalf("NewDownloadTokenPolicy: %v", err)
	}
	if policy.skew != defaultTokenClockSkew {
		t.Fatalf("default skew = %v, want %v", policy.skew, defaultTokenClockSkew)
	}
	if policy.now == nil || policy.secret != testDownloadTokenSecret || policy.serverID != testServerID {
		t.Fatalf("unexpected policy fields: %+v", policy)
	}

	// A nil policy must fail closed rather than panic.
	var nilPolicy *DownloadTokenPolicy
	if _, err := nilPolicy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, newTestUUID(t), "Bearer x"); err == nil {
		t.Fatal("nil policy must deny")
	}
}

func TestDownloadTokenVerificationMatrix(t *testing.T) {
	clock := testDownloadClock()
	policy, err := NewDownloadTokenPolicy(DownloadTokenPolicyConfig{
		Secret:   testDownloadTokenSecret,
		ServerID: testServerID,
		Clock:    clock.Now,
	})
	if err != nil {
		t.Fatalf("NewDownloadTokenPolicy: %v", err)
	}
	attachmentID := newTestUUID(t)

	t.Run("valid token exposes access dimensions", func(t *testing.T) {
		claims := testDownloadClaims(t, func(c *DownloadTokenClaims) { c.AttachmentID = attachmentID })
		token := signDownloadClaims(t, testDownloadTokenSecret, claims)
		access, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token)
		if err != nil {
			t.Fatalf("valid token rejected: %v", err)
		}
		if access.Operation != filetransfer.OpDownload || access.AttachmentID != attachmentID ||
			access.ServerID != testServerID || access.ChannelID != testChannelID ||
			access.UploaderID != claims.UserID {
			t.Fatalf("unexpected AccessRequest: %+v", access)
		}
		// The downloading user is reported in the UploaderID dimension.
		if access.UploaderID == claims.UploaderID {
			t.Fatalf("access user dimension = %q, want requesting user %q", access.UploaderID, claims.UserID)
		}
	})

	t.Run("valid bearer scheme is case-insensitive and tolerates surrounding space", func(t *testing.T) {
		claims := testDownloadClaims(t, func(c *DownloadTokenClaims) { c.AttachmentID = attachmentID })
		token := signDownloadClaims(t, testDownloadTokenSecret, claims)
		for _, value := range []string{"Bearer " + token, "bearer " + token, "BEARER " + token, "  Bearer " + token + "  "} {
			if _, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, value); err != nil {
				t.Fatalf("authorization %q rejected: %v", value, err)
			}
		}
	})

	t.Run("token expired at exp", func(t *testing.T) {
		claims := testDownloadClaims(t, func(c *DownloadTokenClaims) {
			c.AttachmentID = attachmentID
			c.Iat = 1800000000 - 300
			c.Exp = 1800000000
		})
		token := signDownloadClaims(t, testDownloadTokenSecret, claims)
		_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token)
		assertPolicyCode(t, err, "expired")
	})

	t.Run("token valid just before exp", func(t *testing.T) {
		clock.Set(time.Unix(1800000000+299, 0).UTC())
		defer clock.Set(time.Unix(1800000000+10, 0).UTC())
		claims := testDownloadClaims(t, func(c *DownloadTokenClaims) {
			c.AttachmentID = attachmentID
			c.Iat = 1800000000
			c.Exp = 1800000000 + 300
		})
		token := signDownloadClaims(t, testDownloadTokenSecret, claims)
		if _, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token); err != nil {
			t.Fatalf("token valid before exp rejected: %v", err)
		}
	})

	t.Run("iat in the future within skew is accepted and beyond skew rejected", func(t *testing.T) {
		claims := testDownloadClaims(t, func(c *DownloadTokenClaims) {
			c.AttachmentID = attachmentID
			c.Iat = 1800000000 + 10 + 30 // exactly at the 30 second skew boundary
			c.Exp = c.Iat + 300
		})
		token := signDownloadClaims(t, testDownloadTokenSecret, claims)
		if _, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token); err != nil {
			t.Fatalf("iat at skew boundary rejected: %v", err)
		}
		claims.Iat++
		claims.Exp++
		token = signDownloadClaims(t, testDownloadTokenSecret, claims)
		_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token)
		assertPolicyCode(t, err, "unauthorized")
	})

	t.Run("wrong attachment is forbidden", func(t *testing.T) {
		claims := testDownloadClaims(t, nil)
		token := signDownloadClaims(t, testDownloadTokenSecret, claims)
		_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, newTestUUID(t), "Bearer "+token)
		assertPolicyCode(t, err, "forbidden")
	})

	t.Run("delete is always forbidden", func(t *testing.T) {
		claims := testDownloadClaims(t, func(c *DownloadTokenClaims) { c.AttachmentID = attachmentID })
		token := signDownloadClaims(t, testDownloadTokenSecret, claims)
		_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDelete, attachmentID, "Bearer "+token)
		assertPolicyCode(t, err, "forbidden")
	})

	t.Run("malformed authorization values are unauthorized", func(t *testing.T) {
		for _, value := range []string{"", "Bearer", "Bearer ", "Basic abc", "Bearer a b", "Bearer " + strings.Repeat("a", maxDownloadTokenLength+1)} {
			_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, value)
			assertPolicyCode(t, err, "unauthorized")
		}
	})

	validClaims := testDownloadClaims(t, func(c *DownloadTokenClaims) { c.AttachmentID = attachmentID })
	validToken := signDownloadClaims(t, testDownloadTokenSecret, validClaims)
	validParts := strings.Split(validToken, ".")
	if len(validParts) != 2 {
		t.Fatalf("unexpected token shape")
	}

	mutations := []struct {
		name     string
		apply    func(c *DownloadTokenClaims)
		wantCode string
	}{
		{"wrong typ", func(c *DownloadTokenClaims) { c.Typ = "zfvoice-upload-v1" }, "unauthorized"},
		{"empty typ", func(c *DownloadTokenClaims) { c.Typ = "" }, "unauthorized"},
		{"wrong server", func(c *DownloadTokenClaims) { c.ServerID = testOtherServerID }, "forbidden"},
		{"bad server uuid", func(c *DownloadTokenClaims) { c.ServerID = "not-a-uuid" }, "unauthorized"},
		{"server uuid v4", func(c *DownloadTokenClaims) { c.ServerID = "019a0000-0000-4000-8000-000000000001" }, "unauthorized"},
		{"bad attachment uuid", func(c *DownloadTokenClaims) { c.AttachmentID = "not-a-uuid" }, "unauthorized"},
		{"bad channel uuid", func(c *DownloadTokenClaims) { c.ChannelID = "not-a-uuid" }, "unauthorized"},
		{"bad uploader uuid", func(c *DownloadTokenClaims) { c.UploaderID = "not-a-uuid" }, "unauthorized"},
		{"bad user uuid", func(c *DownloadTokenClaims) { c.UserID = "not-a-uuid" }, "unauthorized"},
		{"bad jti", func(c *DownloadTokenClaims) { c.Jti = "not-a-uuid" }, "unauthorized"},
		{"empty jti", func(c *DownloadTokenClaims) { c.Jti = "" }, "unauthorized"},
		{"iat zero", func(c *DownloadTokenClaims) { c.Iat = 0; c.Exp = 300 }, "unauthorized"},
		{"exp zero", func(c *DownloadTokenClaims) { c.Exp = 0 }, "unauthorized"},
		{"exp before iat", func(c *DownloadTokenClaims) { c.Iat = 1800000000; c.Exp = 1800000000 - 1 }, "unauthorized"},
		{"ttl zero", func(c *DownloadTokenClaims) { c.Exp = c.Iat }, "unauthorized"},
		{"ttl over max", func(c *DownloadTokenClaims) { c.Exp = c.Iat + maxDownloadTokenTTLSeconds + 1 }, "unauthorized"},
	}
	for _, tc := range mutations {
		t.Run(tc.name, func(t *testing.T) {
			claims := testDownloadClaims(t, func(c *DownloadTokenClaims) {
				c.AttachmentID = attachmentID
				tc.apply(c)
			})
			token := signDownloadClaims(t, testDownloadTokenSecret, claims)
			_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token)
			assertPolicyCode(t, err, tc.wantCode)
		})
	}

	t.Run("signature and encoding tampering is unauthorized", func(t *testing.T) {
		wrongSecret := signDownloadClaims(t, "another-secret", validClaims)
		tamperedSig := validParts[0] + "." + "B" + validParts[1][1:]
		paddedSig := validParts[0] + "." + validParts[1] + "="
		extraDot := validToken + ".x"
		shortSig := validParts[0] + ".AAAA"
		badSigEncoding := validParts[0] + ".!!!"
		oversized := strings.Repeat("a", maxDownloadTokenLength+1)
		badPayloadEncoding := "!!!." + validParts[1]
		for _, token := range map[string]string{
			"wrong secret":       wrongSecret,
			"tampered signature": tamperedSig,
			"padded signature":   paddedSig,
			"extra dot":          extraDot,
			"short signature":    shortSig,
			"bad sig encoding":   badSigEncoding,
			"oversized":          oversized,
			"bad payload b64":    badPayloadEncoding,
			"no dot":             "abcdef",
			"empty":              "",
			"whitespace":         "abc def",
		} {
			_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token)
			assertPolicyCode(t, err, "unauthorized")
		}
	})

	t.Run("signed payload with unknown or malformed fields is rejected", func(t *testing.T) {
		unknownField := []byte(`{"typ":"zfvoice-download-v1","attachmentId":"` + attachmentID + `","serverId":"` + testServerID +
			`","channelId":"` + testChannelID + `","uploaderId":"` + testUserID + `","userId":"` + testOtherUserID +
			`","iat":1800000000,"exp":1800000300,"jti":"` + newTestUUID(t) + `","extra":true}`)
		trailing := []byte(`{"typ":"zfvoice-download-v1","attachmentId":"` + attachmentID + `","serverId":"` + testServerID +
			`","channelId":"` + testChannelID + `","uploaderId":"` + testUserID + `","userId":"` + testOtherUserID +
			`","iat":1800000000,"exp":1800000300,"jti":"` + newTestUUID(t) + `"}{}`)
		emptyPayload := []byte(``)
		for name, payload := range map[string][]byte{
			"unknown field": unknownField,
			"trailing json": trailing,
			"empty payload": emptyPayload,
		} {
			token := signUploadPayload(testDownloadTokenSecret, payload)
			_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token)
			assertPolicyCode(t, err, "unauthorized")
			_ = name
		}
	})

	t.Run("oversized payload segment is rejected before parsing", func(t *testing.T) {
		payload := base64.RawURLEncoding.EncodeToString([]byte(strings.Repeat("x", maxDownloadTokenPayloadBytes+16)))
		token := signUploadPayload(testDownloadTokenSecret, []byte(strings.Repeat("x", maxDownloadTokenPayloadBytes+16)))
		// Construct a token whose payloadPart exceeds the limit even when its
		// signature is valid, proving the size cap applies independently.
		if len(payload) <= maxDownloadTokenPayloadBytes {
			t.Fatalf("test setup: payload segment too short (%d)", len(payload))
		}
		_, err := policy.AuthorizeAttachment(context.Background(), filetransfer.OpDownload, attachmentID, "Bearer "+token)
		assertPolicyCode(t, err, "unauthorized")
	})
}

func assertPolicyCode(t *testing.T, err error, wantCode string) {
	t.Helper()
	if err == nil {
		t.Fatalf("expected PolicyError %q, got nil", wantCode)
	}
	pe, ok := err.(*PolicyError)
	if !ok {
		t.Fatalf("expected *PolicyError, got %T (%v)", err, err)
	}
	if pe.Code != wantCode {
		t.Fatalf("PolicyError code = %q, want %q (message=%q)", pe.Code, wantCode, pe.Message)
	}
}

func newDownloadTokenTestEnv(t *testing.T) (*testEnv, *DownloadTokenPolicy) {
	t.Helper()
	clock := newFakeClock()
	root := t.TempDir()
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	policy, err := NewDownloadTokenPolicy(DownloadTokenPolicyConfig{
		Secret:   testUploadSecret,
		ServerID: testServerID,
		Clock:    clock.Now,
	})
	if err != nil {
		t.Fatalf("NewDownloadTokenPolicy: %v", err)
	}
	env := newTestEnvFrom(t, clock, engine, root, testUploadSecret, func(cfg *Config) {
		cfg.AttachmentPolicy = policy
	})
	return env, policy
}

func (e *testEnv) attachmentDownloadToken(attachmentID, userID string, mutate func(*DownloadTokenClaims)) string {
	e.t.Helper()
	now := e.clock.Now().UTC().Unix()
	claims := DownloadTokenClaims{
		Typ:          downloadTokenType,
		AttachmentID: attachmentID,
		ServerID:     e.serverID,
		ChannelID:    testChannelID,
		UploaderID:   testUserID,
		UserID:       userID,
		Iat:          now,
		Exp:          now + 300,
		Jti:          newTestUUID(e.t),
	}
	if mutate != nil {
		mutate(&claims)
	}
	return signDownloadClaims(e.t, e.secret, claims)
}

// attachmentDeleteToken mirrors the Worker-issued X-Attachment-Delete-Token:
// same claim shape as the download token, typ "zfvoice-delete-v1".
func (e *testEnv) attachmentDeleteToken(attachmentID, userID string, mutate func(*DownloadTokenClaims)) string {
	e.t.Helper()
	return e.attachmentDownloadToken(attachmentID, userID, func(c *DownloadTokenClaims) {
		c.Typ = deleteTokenType
		if mutate != nil {
			mutate(c)
		}
	})
}

func TestDownloadTokenAuthorizesQueryParameterAndBearerDownloads(t *testing.T) {
	env, _ := newDownloadTokenTestEnv(t)
	uploadToken := env.token(nil)
	f := newTestFile(testChunkSize+32, testChunkSize)
	complete := env.uploadTestFile(uploadToken, "note.txt", "text/plain", f)
	path := "/v1/host/attachments/" + complete.AttachmentID
	downloadToken := env.attachmentDownloadToken(complete.AttachmentID, testOtherUserID, nil)

	// Query parameter credential (the Worker embeds it in downloadUrl).
	req := httptest.NewRequest(http.MethodGet, path+"?download_token="+downloadToken, nil)
	rec := env.do(req)
	if rec.Code != http.StatusOK {
		t.Fatalf("download with query token status = %d; body=%s", rec.Code, rec.Body.String())
	}
	if got, want := rec.Body.String(), string(f.chunks[0])+string(f.chunks[1]); got != want {
		t.Fatalf("download body mismatch (len=%d, want len=%d)", len(got), len(want))
	}
	assertStandardHeaders(t, rec)

	// Range request through the query credential.
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+downloadToken, nil)
	req.Header.Set("Range", "bytes=0-3")
	rec = env.do(req)
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("range download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	if rec.Body.String() != string(f.chunks[0][:4]) {
		t.Fatalf("range body = %q, want %q", rec.Body.String(), string(f.chunks[0][:4]))
	}

	// Same token presented as an Authorization header.
	req = env.jsonRequest(http.MethodGet, path, "", "", nil)
	req.Header.Set("Authorization", "Bearer "+downloadToken)
	rec = env.do(req)
	if rec.Code != http.StatusOK {
		t.Fatalf("download with bearer token status = %d; body=%s", rec.Code, rec.Body.String())
	}

	// A download token in the query parameter is never accepted for DELETE;
	// the download_token query parameter is download-only and fails as 400.
	req = httptest.NewRequest(http.MethodDelete, path+"?download_token="+downloadToken, nil)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
	assertStandardHeaders(t, rec)

	// As a Bearer credential the download token is recognized but its type
	// does not authorize DELETE, so the policy rejects it with 403 forbidden.
	req = httptest.NewRequest(http.MethodDelete, path, nil)
	req.Header.Set("Authorization", "Bearer "+downloadToken)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")
	assertStandardHeaders(t, rec)

	// The attachment still exists after the rejected delete.
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+downloadToken, nil)
	if rec = env.do(req); rec.Code != http.StatusOK {
		t.Fatalf("attachment missing after rejected delete: status=%d", rec.Code)
	}

	// Missing credentials fail as unauthorized (the policy is installed).
	rec = env.do(env.jsonRequest(http.MethodGet, path, "", "", nil))
	assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")

	// Expired, foreign-server and wrong-attachment tokens are rejected.
	expired := env.attachmentDownloadToken(complete.AttachmentID, testOtherUserID, func(c *DownloadTokenClaims) {
		c.Iat = c.Iat - 400
		c.Exp = c.Iat + 300
	})
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+expired, nil)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusUnauthorized, "expired")

	foreign := env.attachmentDownloadToken(complete.AttachmentID, testOtherUserID, func(c *DownloadTokenClaims) {
		c.ServerID = testOtherServerID
	})
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+foreign, nil)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")

	wrongAttachment := env.attachmentDownloadToken(newTestUUID(t), testOtherUserID, nil)
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+wrongAttachment, nil)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")

	// A token issued for this attachment, signed with another secret.
	badSignature := env.attachmentDownloadToken(complete.AttachmentID, testOtherUserID, nil)
	badSignature = "A" + badSignature
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+badSignature, nil)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
}

func TestDeleteTokenAuthorizesOnlyDeleteOfBoundAttachment(t *testing.T) {
	env, _ := newDownloadTokenTestEnv(t)
	uploadToken := env.token(nil)
	f := newTestFile(testChunkSize, testChunkSize)
	complete := env.uploadTestFile(uploadToken, "note.txt", "text/plain", f)
	path := "/v1/host/attachments/" + complete.AttachmentID
	downloadToken := env.attachmentDownloadToken(complete.AttachmentID, testOtherUserID, nil)
	deleteToken := env.attachmentDeleteToken(complete.AttachmentID, testUserID, nil)

	// A delete token never authorizes downloads, through either credential
	// channel.
	req := httptest.NewRequest(http.MethodGet, path+"?download_token="+deleteToken, nil)
	rec := env.do(req)
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")
	assertStandardHeaders(t, rec)

	req = httptest.NewRequest(http.MethodGet, path, nil)
	req.Header.Set("Authorization", "Bearer "+deleteToken)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusForbidden, "forbidden")

	// download_token query parameter is download-only, including delete tokens.
	req = httptest.NewRequest(http.MethodDelete, path+"?download_token="+deleteToken, nil)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusBadRequest, "bad_request")

	// Expired, foreign-server, wrong-attachment and wrong-secret delete tokens
	// all fail closed and leave the attachment intact.
	expired := env.attachmentDeleteToken(complete.AttachmentID, testUserID, func(c *DownloadTokenClaims) {
		c.Iat = c.Iat - 400
		c.Exp = c.Iat + 300
	})
	foreign := env.attachmentDeleteToken(complete.AttachmentID, testUserID, func(c *DownloadTokenClaims) {
		c.ServerID = testOtherServerID
	})
	wrongAttachment := env.attachmentDeleteToken(newTestUUID(t), testUserID, nil)
	wrongSecret := signDownloadClaims(t, "another-secret", DownloadTokenClaims{
		Typ:          deleteTokenType,
		AttachmentID: complete.AttachmentID,
		ServerID:     env.serverID,
		ChannelID:    testChannelID,
		UploaderID:   testUserID,
		UserID:       testUserID,
		Iat:          env.clock.Now().UTC().Unix(),
		Exp:          env.clock.Now().UTC().Unix() + 300,
		Jti:          newTestUUID(t),
	})
	for name, tc := range map[string]struct {
		token     string
		wantCode  int
		wantError string
	}{
		"expired":          {expired, http.StatusUnauthorized, "expired"},
		"foreign server":   {foreign, http.StatusForbidden, "forbidden"},
		"wrong attachment": {wrongAttachment, http.StatusForbidden, "forbidden"},
		"wrong secret":     {wrongSecret, http.StatusUnauthorized, "unauthorized"},
	} {
		t.Run(name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodDelete, path, nil)
			req.Header.Set("Authorization", "Bearer "+tc.token)
			rec := env.do(req)
			assertAPIError(t, rec, tc.wantCode, tc.wantError)
			assertStandardHeaders(t, rec)
		})
	}
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+downloadToken, nil)
	if rec = env.do(req); rec.Code != http.StatusOK {
		t.Fatalf("attachment missing after rejected deletes: status=%d", rec.Code)
	}

	// Missing credentials for DELETE remain unauthorized.
	rec = env.do(env.jsonRequest(http.MethodDelete, path, "", "", nil))
	assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")

	// A valid delete token authorizes exactly one DELETE.
	req = httptest.NewRequest(http.MethodDelete, path, nil)
	req.Header.Set("Authorization", "Bearer "+deleteToken)
	rec = env.do(req)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("delete with delete token status = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertStandardHeaders(t, rec)

	// The attachment is gone for downloads and repeated deletes.
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+downloadToken, nil)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusNotFound, "not_found")
	req = httptest.NewRequest(http.MethodDelete, path, nil)
	req.Header.Set("Authorization", "Bearer "+deleteToken)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusNotFound, "not_found")

	// A fresh delete token for an already-deleted attachment also fails as 404
	// (the engine checks the tombstone before authorizing).
	freshDeleteToken := env.attachmentDeleteToken(complete.AttachmentID, testUserID, nil)
	req = httptest.NewRequest(http.MethodDelete, path, nil)
	req.Header.Set("Authorization", "Bearer "+freshDeleteToken)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusNotFound, "not_found")
}

func TestDownloadTokenCredentialConflictsAndMalformedQuery(t *testing.T) {
	env, _ := newDownloadTokenTestEnv(t)
	uploadToken := env.token(nil)
	f := newTestFile(testChunkSize, testChunkSize)
	complete := env.uploadTestFile(uploadToken, "note.txt", "text/plain", f)
	path := "/v1/host/attachments/" + complete.AttachmentID
	downloadToken := env.attachmentDownloadToken(complete.AttachmentID, testOtherUserID, nil)

	// Authorization header and download_token together are ambiguous.
	req := env.jsonRequest(http.MethodGet, path+"?download_token="+downloadToken, "", "", nil)
	req.Header.Set("Authorization", "Bearer "+downloadToken)
	rec := env.do(req)
	assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
	assertStandardHeaders(t, rec)

	// Even an unrelated Authorization header conflicts.
	req = env.jsonRequest(http.MethodGet, path+"?download_token="+downloadToken, "", "", nil)
	req.Header.Set("Authorization", "Bearer some-session-token")
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusBadRequest, "bad_request")

	// Duplicate, empty and whitespace query values are rejected explicitly.
	for name, query := range map[string]string{
		"duplicate":  "download_token=" + downloadToken + "&download_token=" + downloadToken,
		"empty":      "download_token=",
		"whitespace": "download_token=%20abc",
	} {
		t.Run(name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, path+"?"+query, nil)
			rec := env.do(req)
			if name == "whitespace" {
				assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
				return
			}
			assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
		})
	}
}

func TestDownloadTokenPolicyFeedsRateLimitAndAccessDimensions(t *testing.T) {
	env, _ := newDownloadTokenTestEnv(t)
	uploadToken := env.token(nil)
	f := newTestFile(testChunkSize, testChunkSize)
	complete := env.uploadTestFile(uploadToken, "note.txt", "text/plain", f)
	path := "/v1/host/attachments/" + complete.AttachmentID

	// Install a user-dimension download limit of 1 and reconfigure the handler
	// while keeping the download token policy.
	env.handler = mustHandler(t, env, func(cfg *Config) {
		policy, err := NewDownloadTokenPolicy(DownloadTokenPolicyConfig{
			Secret:   env.secret,
			ServerID: env.serverID,
			Clock:    env.clock.Now,
		})
		if err != nil {
			t.Fatalf("NewDownloadTokenPolicy: %v", err)
		}
		cfg.AttachmentPolicy = policy
		cfg.DownloadUserRequestsPerMinute = 1
	})

	first := env.attachmentDownloadToken(complete.AttachmentID, testOtherUserID, nil)
	req := httptest.NewRequest(http.MethodGet, path+"?download_token="+first, nil)
	rec := env.do(req)
	if rec.Code != http.StatusOK {
		t.Fatalf("first download status = %d; body=%s", rec.Code, rec.Body.String())
	}

	// A second token for the same user hits the user bucket even though the
	// token differs.
	second := env.attachmentDownloadToken(complete.AttachmentID, testOtherUserID, nil)
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+second, nil)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusTooManyRequests, "rate_limited")

	// Another user is unaffected by the first user's bucket.
	otherUser := env.attachmentDownloadToken(complete.AttachmentID, testUserID, nil)
	req = httptest.NewRequest(http.MethodGet, path+"?download_token="+otherUser, nil)
	rec = env.do(req)
	if rec.Code != http.StatusOK {
		t.Fatalf("other user download status = %d; body=%s", rec.Code, rec.Body.String())
	}
}
