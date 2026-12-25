package hostdata

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

// fixedWorkerToken was generated with Node.js using the exact
// control-plane/worker/src/routes/uploads.js issueUploadToken algorithm:
//
//	secret = "test-upload-secret-0123456789abcdef"
//	payload = {"typ":"zfvoice-upload-v1","serverId":"019a0000-0000-7000-8000-000000000001",
//	  "channelId":"019a0000-0000-7000-8000-000000000002",
//	  "userId":"019a0000-0000-7000-8000-000000000003",
//	  "maxBytes":5000000000,"chunkSize":1048576,
//	  "iat":1800000000,"exp":1800000900,
//	  "jti":"019a0000-0000-7000-8000-000000000004"}
//	token = base64url(payload) + "." + base64url(HMAC-SHA256(secret, base64url(payload)))
const fixedWorkerToken = "eyJ0eXAiOiJ6ZnZvaWNlLXVwbG9hZC12MSIsInNlcnZlcklkIjoiMDE5YTAwMDAtMDAwMC03MDAwLTgwMDAtMDAwMDAwMDAwMDAxIiwiY2hhbm5lbElkIjoiMDE5YTAwMDAtMDAwMC03MDAwLTgwMDAtMDAwMDAwMDAwMDAyIiwidXNlcklkIjoiMDE5YTAwMDAtMDAwMC03MDAwLTgwMDAtMDAwMDAwMDAwMDAzIiwibWF4Qnl0ZXMiOjUwMDAwMDAwMDAsImNodW5rU2l6ZSI6MTA0ODU3NiwiaWF0IjoxODAwMDAwMDAwLCJleHAiOjE4MDAwMDA5MDAsImp0aSI6IjAxOWEwMDAwLTAwMDAtNzAwMC04MDAwLTAwMDAwMDAwMDAwNCJ9.AF67uExXSQEnafx_Yd7b8amcOGsCxIF7svFVS_Fj9ZE"

const fixedWorkerSecret = "test-upload-secret-0123456789abcdef"

func fixedVectorClock() *fakeClock {
	c := newFakeClock()
	c.Set(time.Unix(1800000000+10, 0).UTC())
	return c
}

func TestUploadTokenFixedWorkerVector(t *testing.T) {
	clock := fixedVectorClock()
	root := t.TempDir()
	env := newTestEnvFrom(t, clock, mustEngineWithRoot(t, clock, root), root, testUploadSecret, nil)
	h := env.handler.(*handler)

	claims, herr := h.verifyUploadToken(fixedWorkerToken, clock.Now())
	if herr != nil {
		t.Fatalf("fixed Worker token rejected: %+v", herr)
	}
	if claims.Typ != "zfvoice-upload-v1" || claims.ServerID != testServerID || claims.ChannelID != testChannelID ||
		claims.UserID != testUserID || claims.MaxBytes != 5000000000 || claims.ChunkSize != 1048576 ||
		claims.Iat != 1800000000 || claims.Exp != 1800000900 || claims.Jti != "019a0000-0000-7000-8000-000000000004" {
		t.Fatalf("unexpected claims: %+v", claims)
	}

	// Tampered payload and tampered signature must both fail closed.
	parts := strings.Split(fixedWorkerToken, ".")
	if len(parts) != 2 {
		t.Fatalf("unexpected fixed token shape")
	}
	tamperedPayload := "A" + parts[0][1:] + "." + parts[1]
	if _, herr := h.verifyUploadToken(tamperedPayload, clock.Now()); herr == nil || herr.Code != "unauthorized" {
		t.Fatalf("tampered payload = %+v, want unauthorized", herr)
	}
	tamperedSig := parts[0] + "." + "B" + parts[1][1:]
	if _, herr := h.verifyUploadToken(tamperedSig, clock.Now()); herr == nil || herr.Code != "unauthorized" {
		t.Fatalf("tampered signature = %+v, want unauthorized", herr)
	}
	paddedSig := parts[0] + "." + parts[1] + "="
	if _, herr := h.verifyUploadToken(paddedSig, clock.Now()); herr == nil || herr.Code != "unauthorized" {
		t.Fatalf("padded signature = %+v, want unauthorized", herr)
	}
}

func TestUploadTokenVerificationMatrix(t *testing.T) {
	clock := fixedVectorClock()
	root := t.TempDir()
	env := newTestEnvFrom(t, clock, mustEngineWithRoot(t, clock, root), root, fixedWorkerSecret, nil)
	h := env.handler.(*handler)
	now := clock.Now()

	rawPayload := []byte(`{"typ":"zfvoice-upload-v1","serverId":"` + testServerID + `","channelId":"` + testChannelID + `","userId":"` + testUserID + `","maxBytes":5000000000,"chunkSize":1048576,"iat":1800000000,"exp":1800000900,"jti":"019a0000-0000-7000-8000-000000000004"}`)

	cases := []struct {
		name      string
		token     string
		secret    string
		now       time.Time
		wantCode  string
		wantAllow bool
	}{
		{name: "valid", token: fixedWorkerToken, secret: fixedWorkerSecret, now: now, wantAllow: true},
		{name: "valid at iat", token: fixedWorkerToken, secret: fixedWorkerSecret, now: time.Unix(1800000000, 0).UTC(), wantAllow: true},
		{name: "valid just before exp", token: fixedWorkerToken, secret: fixedWorkerSecret, now: time.Unix(1800000899, 0).UTC(), wantAllow: true},
		{name: "expired at exp", token: fixedWorkerToken, secret: fixedWorkerSecret, now: time.Unix(1800000900, 0).UTC(), wantCode: "expired"},
		{name: "wrong secret", token: fixedWorkerToken, secret: "another-secret", now: now, wantCode: "unauthorized"},
		{name: "empty secret", token: fixedWorkerToken, secret: "", now: now, wantCode: "service_unavailable"},
		{name: "no dot", token: "abcdef", secret: fixedWorkerSecret, now: now, wantCode: "unauthorized"},
		{name: "extra dot", token: fixedWorkerToken + ".x", secret: fixedWorkerSecret, now: now, wantCode: "unauthorized"},
		{name: "invalid base64 signature", token: strings.Split(fixedWorkerToken, ".")[0] + ".!!!", secret: fixedWorkerSecret, now: now, wantCode: "unauthorized"},
		{name: "short signature", token: strings.Split(fixedWorkerToken, ".")[0] + ".AAAA", secret: fixedWorkerSecret, now: now, wantCode: "unauthorized"},
		{name: "oversized", token: strings.Repeat("a", maxUploadTokenLength+1), secret: fixedWorkerSecret, now: now, wantCode: "unauthorized"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			h.secret = tc.secret
			claims, herr := h.verifyUploadToken(tc.token, tc.now)
			if tc.wantAllow {
				if herr != nil {
					t.Fatalf("unexpected error: %+v", herr)
				}
				if claims.Jti != "019a0000-0000-7000-8000-000000000004" {
					t.Fatalf("claims jti = %q", claims.Jti)
				}
				return
			}
			if herr == nil || herr.Code != tc.wantCode {
				t.Fatalf("error = %+v, want code %q", herr, tc.wantCode)
			}
		})
	}

	// Claim mutations with valid signatures.
	base := uploadClaims{
		Typ: uploadTokenType, ServerID: testServerID, ChannelID: testChannelID, UserID: testUserID,
		MaxBytes: filetransfer.MaxUploadBytes, ChunkSize: testChunkSize,
		Iat: 1800000000, Exp: 1800000900, Jti: "019a0000-0000-7000-8000-000000000004",
	}
	mutate := []struct {
		name     string
		apply    func(c *uploadClaims)
		wantCode string
	}{
		{"wrong typ", func(c *uploadClaims) { c.Typ = "zfvoice-upload-v2" }, "unauthorized"},
		{"wrong server", func(c *uploadClaims) { c.ServerID = testOtherServerID }, "forbidden"},
		{"bad server uuid", func(c *uploadClaims) { c.ServerID = "not-a-uuid" }, "unauthorized"},
		{"bad channel uuid", func(c *uploadClaims) { c.ChannelID = "not-a-uuid" }, "unauthorized"},
		{"bad user uuid", func(c *uploadClaims) { c.UserID = "not-a-uuid" }, "unauthorized"},
		{"bad jti", func(c *uploadClaims) { c.Jti = "not-a-uuid" }, "unauthorized"},
		{"maxBytes too large", func(c *uploadClaims) { c.MaxBytes = filetransfer.MaxUploadBytes + 1 }, "unauthorized"},
		{"maxBytes zero", func(c *uploadClaims) { c.MaxBytes = 0 }, "unauthorized"},
		{"chunkSize too small", func(c *uploadClaims) { c.ChunkSize = filetransfer.MinChunkSize - 1 }, "unauthorized"},
		{"chunkSize too large", func(c *uploadClaims) { c.ChunkSize = filetransfer.MaxChunkSize + 1 }, "unauthorized"},
		{"exp before iat", func(c *uploadClaims) { c.Exp = c.Iat }, "unauthorized"},
		{"ttl over 900", func(c *uploadClaims) { c.Exp = c.Iat + 901 }, "unauthorized"},
		{"iat zero", func(c *uploadClaims) { c.Iat = 0; c.Exp = 900 }, "unauthorized"},
		{"iat in future", func(c *uploadClaims) { c.Iat = 1800000000 + 3600; c.Exp = c.Iat + 900 }, "unauthorized"},
		{"iat slightly in future within skew", func(c *uploadClaims) { c.Iat = now.Unix() + 10; c.Exp = c.Iat + 900 }, ""},
		{"expired", func(c *uploadClaims) { c.Iat = 1799999000; c.Exp = 1799999900 }, "expired"},
	}
	for _, tc := range mutate {
		t.Run("claim_"+tc.name, func(t *testing.T) {
			c := base
			tc.apply(&c)
			payload, err := json.Marshal(c)
			if err != nil {
				t.Fatal(err)
			}
			token := signUploadPayload(fixedWorkerSecret, payload)
			_, herr := h.verifyUploadToken(token, now)
			if tc.wantCode == "" {
				if herr != nil {
					t.Fatalf("unexpected error: %+v", herr)
				}
				return
			}
			if herr == nil || herr.Code != tc.wantCode {
				t.Fatalf("error = %+v, want %q", herr, tc.wantCode)
			}
		})
	}

	// Payload shape errors with valid signatures.
	shapeCases := []struct {
		name    string
		payload []byte
	}{
		{"malformed json", []byte(`{"typ":`)},
		{"trailing json", append(append([]byte{}, rawPayload...), []byte(` {}`)...)},
		{"unknown field", []byte(strings.Replace(string(rawPayload), `"typ":`, `"extra":1,"typ":`, 1))},
		{"array payload", []byte(`[]`)},
		{"null payload", []byte(`null`)},
	}
	for _, tc := range shapeCases {
		t.Run("shape_"+tc.name, func(t *testing.T) {
			token := signUploadPayload(fixedWorkerSecret, tc.payload)
			if _, herr := h.verifyUploadToken(token, now); herr == nil || herr.Code != "unauthorized" {
				t.Fatalf("error = %+v, want unauthorized", herr)
			}
		})
	}

	// Payload must be raw base64url; padding is rejected by strict decoding.
	paddedPayload := base64.RawURLEncoding.EncodeToString(rawPayload) + "="
	token := paddedPayload + "." + strings.Split(fixedWorkerToken, ".")[1]
	if _, herr := h.verifyUploadToken(token, now); herr == nil || herr.Code != "unauthorized" {
		t.Fatalf("padded payload = %+v, want unauthorized", herr)
	}
}

func mustEngineWithRoot(t *testing.T, clock *fakeClock, root string) *filetransfer.Engine {
	t.Helper()
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	return engine
}

func TestUploadEndpointAuthenticationErrors(t *testing.T) {
	env := newTestEnv(t, nil)
	missingSession := newTestUUID(t)
	validToken := env.token(nil)

	t.Run("missing authorization", func(t *testing.T) {
		rec := env.do(env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missingSession, "", "", nil))
		assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
	})
	t.Run("malformed schemes", func(t *testing.T) {
		for _, header := range []string{"Basic abcdef", "Bearer", "Bearer ", "Bearer  " + validToken, "Token " + validToken, validToken} {
			req := env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missingSession, "", "", nil)
			req.Header.Set("Authorization", header)
			rec := env.do(req)
			assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
			env.assertNoLeak(rec, validToken)
		}
	})
	t.Run("lowercase bearer scheme accepted", func(t *testing.T) {
		req := env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missingSession, "", "", nil)
		req.Header.Set("Authorization", "bearer "+validToken)
		rec := env.do(req)
		assertAPIError(t, rec, http.StatusNotFound, "not_found")
	})
	t.Run("duplicate authorization headers rejected", func(t *testing.T) {
		req := env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missingSession, "", "", nil)
		req.Header.Add("Authorization", "Bearer "+validToken)
		req.Header.Add("Authorization", "Bearer "+validToken)
		rec := env.do(req)
		assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
	})
	t.Run("expired token", func(t *testing.T) {
		token := env.token(nil)
		env.clock.Advance(900 * time.Second)
		rec := env.do(env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missingSession, token, "", nil))
		assertAPIError(t, rec, http.StatusUnauthorized, "expired")
		env.assertNoLeak(rec, token)
	})
	t.Run("wrong server token", func(t *testing.T) {
		token := env.token(func(c *uploadClaims) { c.ServerID = testOtherServerID })
		rec := env.do(env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missingSession, token, "", nil))
		assertAPIError(t, rec, http.StatusForbidden, "forbidden")
		env.assertNoLeak(rec, token)
	})
	t.Run("tampered token", func(t *testing.T) {
		token := env.token(nil)
		tampered := "x" + token[1:]
		rec := env.do(env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missingSession, tampered, "", nil))
		assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
		env.assertNoLeak(rec, token)
		env.assertNoLeak(rec, tampered)
	})
	t.Run("missing secret fails closed with 503", func(t *testing.T) {
		noSecret := newTestEnv(t, func(cfg *Config) { cfg.UploadTokenSecret = "" })
		token := signUploadPayload(testUploadSecret, []byte(`{}`))
		for _, req := range []*http.Request{
			noSecret.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), createBody("a.pdf", "application/pdf", 1, strings.Repeat("0", 64))),
			noSecret.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missingSession, token, "", nil),
			noSecret.jsonRequest(http.MethodPut, "/v1/host/uploads/"+missingSession+"/chunks/0", token, "", []byte("x")),
			noSecret.jsonRequest(http.MethodPost, "/v1/host/uploads/"+missingSession+"/complete", token, newTestUUID(t), []byte(`{}`)),
			noSecret.jsonRequest(http.MethodDelete, "/v1/host/uploads/"+missingSession, token, "", nil),
		} {
			rec := noSecret.do(req)
			assertAPIError(t, rec, http.StatusServiceUnavailable, "service_unavailable")
			noSecret.assertNoLeak(rec, token)
		}
	})
}
