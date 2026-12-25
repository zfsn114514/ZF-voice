package hostdata

import (
	"bytes"
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

type rateLimitOptions struct {
	uploadServer    int64
	uploadChannel   int64
	uploadUser      int64
	downloadServer  int64
	downloadChannel int64
	downloadUser    int64
}

func newRateLimitEnv(t *testing.T, opts rateLimitOptions, mutate func(cfg *Config)) *testEnv {
	t.Helper()
	return newTestEnv(t, func(cfg *Config) {
		cfg.UploadServerRequestsPerMinute = opts.uploadServer
		cfg.UploadChannelRequestsPerMinute = opts.uploadChannel
		cfg.UploadUserRequestsPerMinute = opts.uploadUser
		cfg.DownloadServerRequestsPerMinute = opts.downloadServer
		cfg.DownloadChannelRequestsPerMinute = opts.downloadChannel
		cfg.DownloadUserRequestsPerMinute = opts.downloadUser
		if mutate != nil {
			mutate(cfg)
		}
	})
}

// rateLimitFullAccessPolicy authorizes every attachment operation and returns
// all three dimensions so download/delete rate limits can be exercised.
func rateLimitFullAccessPolicy() AttachmentPolicy {
	return policyFunc(func(ctx context.Context, op filetransfer.Operation, attachmentID, _ string) (filetransfer.AccessRequest, error) {
		return filetransfer.AccessRequest{
			Operation:    op,
			AttachmentID: attachmentID,
			ServerID:     testServerID,
			ChannelID:    testChannelID,
			UploaderID:   testUserID,
		}, nil
	})
}

// rateLimitWindowReset returns the Unix second at which the current one-minute
// aligned rate-limit window resets for env's fake clock.
func rateLimitWindowReset(env *testEnv) int64 {
	now := env.clock.Now().UTC()
	return now.Truncate(time.Minute).Add(time.Minute).Unix()
}

func assertRateLimitHeaders(t *testing.T, rec *httptest.ResponseRecorder, limit, remaining int, resetUnix int64) {
	t.Helper()
	assertStandardHeaders(t, rec)
	if got, want := rec.Header().Get(headerRateLimitLimit), strconv.Itoa(limit); got != want {
		t.Fatalf("%s = %q, want %q; body=%s", headerRateLimitLimit, got, want, rec.Body.String())
	}
	if got, want := rec.Header().Get(headerRateLimitRemaining), strconv.Itoa(remaining); got != want {
		t.Fatalf("%s = %q, want %q; body=%s", headerRateLimitRemaining, got, want, rec.Body.String())
	}
	if got, want := rec.Header().Get(headerRateLimitReset), strconv.FormatInt(resetUnix, 10); got != want {
		t.Fatalf("%s = %q, want %q; body=%s", headerRateLimitReset, got, want, rec.Body.String())
	}
}

func assertRateLimitedResponse(t *testing.T, env *testEnv, rec *httptest.ResponseRecorder, limit, remaining int) decodedErrorEnvelope {
	t.Helper()
	reset := rateLimitWindowReset(env)
	assertRateLimitHeaders(t, rec, limit, remaining, reset)
	env0 := assertAPIError(t, rec, http.StatusTooManyRequests, "rate_limited")
	if env0.Error.Message != rateLimitExceededMessage {
		t.Fatalf("429 message = %q, want %q", env0.Error.Message, rateLimitExceededMessage)
	}
	now := env.clock.Now().UTC()
	wait := time.Unix(reset, 0).Sub(now)
	wantRetry := int((wait + time.Second - 1) / time.Second)
	if wantRetry < 1 {
		wantRetry = 1
	}
	if got, want := rec.Header().Get(headerRetryAfter), strconv.Itoa(wantRetry); got != want {
		t.Fatalf("Retry-After = %q, want %q; reset=%d now=%v", got, want, reset, now)
	}
	return env0
}

func authGet(env *testEnv, path, token string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodGet, path, nil)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	return env.do(req)
}

func TestNewHandlerRejectsNegativeRequestRateLimits(t *testing.T) {
	cases := []struct {
		name   string
		mutate func(*Config)
	}{
		{"upload server", func(c *Config) { c.UploadServerRequestsPerMinute = -1 }},
		{"upload channel", func(c *Config) { c.UploadChannelRequestsPerMinute = -1 }},
		{"upload user", func(c *Config) { c.UploadUserRequestsPerMinute = -1 }},
		{"download server", func(c *Config) { c.DownloadServerRequestsPerMinute = -1 }},
		{"download channel", func(c *Config) { c.DownloadChannelRequestsPerMinute = -1 }},
		{"download user", func(c *Config) { c.DownloadUserRequestsPerMinute = -1 }},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			clock := newFakeClock()
			engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: t.TempDir(), Clock: clock.Now})
			if err != nil {
				t.Fatalf("NewEngine: %v", err)
			}
			cfg := Config{
				Engine:            engine,
				ServerID:          testServerID,
				UploadTokenSecret: testUploadSecret,
				Clock:             clock.Now,
			}
			tc.mutate(&cfg)
			if _, err := NewHandler(cfg); err == nil {
				t.Fatalf("NewHandler accepted %s = -1", tc.name)
			}
		})
	}
}

func TestDisabledRateLimitsUseSentinelHeadersAndNeverThrottle(t *testing.T) {
	env := newRateLimitEnv(t, rateLimitOptions{}, nil)
	token := env.token(nil)
	f := newTestFile(8, testChunkSize)
	session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)

	// With every dimension disabled, repeated requests are admitted and carry
	// the documented 0/0/0 sentinel headers without Retry-After.
	for i := 0; i < 10; i++ {
		rec := authGet(env, "/v1/host/uploads/"+session.UploadSessionID, token)
		if rec.Code != http.StatusOK {
			t.Fatalf("disabled GET #%d status = %d; body=%s", i+1, rec.Code, rec.Body.String())
		}
		assertRateLimitHeaders(t, rec, 0, 0, 0)
		if got := rec.Header().Get(headerRetryAfter); got != "" {
			t.Fatalf("disabled response has Retry-After %q", got)
		}
	}

	// Responses that never reach authentication or a limiter bucket also carry
	// the sentinel headers (404, 405, 401).
	rec := env.do(httptest.NewRequest(http.MethodGet, "/v1/host/unknown", nil))
	assertAPIError(t, rec, http.StatusNotFound, "not_found")
	assertRateLimitHeaders(t, rec, 0, 0, 0)

	req := httptest.NewRequest(http.MethodPost, "/v1/host/uploads/"+session.UploadSessionID, nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rec = env.do(req)
	if rec.Code != http.StatusMethodNotAllowed || rec.Header().Get("Allow") != "GET, DELETE" {
		t.Fatalf("405 response = %d Allow=%q", rec.Code, rec.Header().Get("Allow"))
	}
	assertRateLimitHeaders(t, rec, 0, 0, 0)

	rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", "", newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
	assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
	assertRateLimitHeaders(t, rec, 0, 0, 0)
}

func TestUploadEndpointsReturnRateLimited429(t *testing.T) {
	f := newTestFile(8, testChunkSize)

	t.Run("create", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
		token := env.token(nil)
		first := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		if first.Code != http.StatusCreated {
			t.Fatalf("first create status = %d; body=%s", first.Code, first.Body.String())
		}
		assertRateLimitHeaders(t, first, 1, 0, rateLimitWindowReset(env))

		// The second attempt omits Idempotency-Key and carries a counting body:
		// the limiter must reject before header validation or body reads.
		body := createBody("b.pdf", "application/pdf", f.total, f.sha256Hex)
		reader := &countingReader{remaining: int64(len(body))}
		req := httptest.NewRequest(http.MethodPost, "/v1/host/uploads", reader)
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/json")
		rec := env.do(req)
		assertRateLimitedResponse(t, env, rec, 1, 0)
		if reader.read != 0 {
			t.Fatalf("429 read %d body bytes, want 0", reader.read)
		}
		env.assertNoLeak(rec, token)
	})

	t.Run("get session", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
		token := env.token(nil)
		session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)
		env.clock.Advance(time.Minute)

		first := authGet(env, "/v1/host/uploads/"+session.UploadSessionID, token)
		if first.Code != http.StatusOK {
			t.Fatalf("first GET status = %d; body=%s", first.Code, first.Body.String())
		}
		assertRateLimitHeaders(t, first, 1, 0, rateLimitWindowReset(env))

		second := authGet(env, "/v1/host/uploads/"+session.UploadSessionID, token)
		assertRateLimitedResponse(t, env, second, 1, 0)
	})

	t.Run("put chunk", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
		token := env.token(nil)
		session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)
		env.clock.Advance(time.Minute)

		chunk := f.chunks[0]
		req := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), bytes.NewReader(chunk))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("X-Chunk-Sha256", f.hashes[0])
		first := env.do(req)
		if first.Code != http.StatusOK {
			t.Fatalf("first PUT status = %d; body=%s", first.Code, first.Body.String())
		}
		assertRateLimitHeaders(t, first, 1, 0, rateLimitWindowReset(env))

		// A duplicate chunk would normally be idempotent 200; the limiter must
		// reject it before reading the body or touching the engine.
		reader := &countingReader{remaining: int64(len(chunk))}
		req = httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), reader)
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("X-Chunk-Sha256", f.hashes[0])
		rec := env.do(req)
		assertRateLimitedResponse(t, env, rec, 1, 0)
		if reader.read != 0 {
			t.Fatalf("429 PUT read %d body bytes, want 0", reader.read)
		}
	})

	t.Run("complete", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
		token := env.token(nil)
		session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)
		env.clock.Advance(time.Minute)

		// First complete attempt is an invalid body: it still consumes the
		// window allowance (limiter runs before body validation).
		first := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads/"+session.UploadSessionID+"/complete", token, newTestUUID(t), []byte(`{}`)))
		assertAPIError(t, first, http.StatusBadRequest, "validation_error")
		assertRateLimitHeaders(t, first, 1, 0, rateLimitWindowReset(env))

		body := completeBody("a.pdf", "application/pdf", f.total, f.sha256Hex)
		reader := &countingReader{remaining: int64(len(body))}
		req := httptest.NewRequest(http.MethodPost, "/v1/host/uploads/"+session.UploadSessionID+"/complete", reader)
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Idempotency-Key", newTestUUID(t))
		rec := env.do(req)
		assertRateLimitedResponse(t, env, rec, 1, 0)
		if reader.read != 0 {
			t.Fatalf("429 complete read %d body bytes, want 0", reader.read)
		}
		still, err := env.engine.GetSession(context.Background(), session.UploadSessionID)
		if err != nil {
			t.Fatalf("GetSession: %v", err)
		}
		if still.Status != "active" {
			t.Fatalf("429 changed session status to %q", still.Status)
		}
	})

	t.Run("abort", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
		token := env.token(nil)
		session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)
		env.clock.Advance(time.Minute)

		req := httptest.NewRequest(http.MethodDelete, "/v1/host/uploads/"+session.UploadSessionID, nil)
		req.Header.Set("Authorization", "Bearer "+token)
		first := env.do(req)
		if first.Code != http.StatusNoContent {
			t.Fatalf("first abort status = %d; body=%s", first.Code, first.Body.String())
		}
		assertRateLimitHeaders(t, first, 1, 0, rateLimitWindowReset(env))

		req = httptest.NewRequest(http.MethodDelete, "/v1/host/uploads/"+session.UploadSessionID, nil)
		req.Header.Set("Authorization", "Bearer "+token)
		second := env.do(req)
		assertRateLimitedResponse(t, env, second, 1, 0)
	})
}

func TestDownloadEndpointsReturnRateLimited429(t *testing.T) {
	f := newTestFile(8, testChunkSize)

	t.Run("get attachment", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{downloadUser: 1}, func(cfg *Config) {
			cfg.AttachmentPolicy = rateLimitFullAccessPolicy()
		})
		done := env.uploadTestFile(env.token(nil), "a.pdf", "application/pdf", f)

		first := env.do(httptest.NewRequest(http.MethodGet, "/v1/host/attachments/"+done.AttachmentID, nil))
		if first.Code != http.StatusOK {
			t.Fatalf("first download status = %d; body=%s", first.Code, first.Body.String())
		}
		if !bytes.Equal(first.Body.Bytes(), f.chunks[0]) {
			t.Fatal("download body mismatch")
		}
		assertRateLimitHeaders(t, first, 1, 0, rateLimitWindowReset(env))

		second := env.do(httptest.NewRequest(http.MethodGet, "/v1/host/attachments/"+done.AttachmentID, nil))
		assertRateLimitedResponse(t, env, second, 1, 0)
	})

	t.Run("delete attachment", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{downloadUser: 1}, func(cfg *Config) {
			cfg.AttachmentPolicy = rateLimitFullAccessPolicy()
		})
		done := env.uploadTestFile(env.token(nil), "a.pdf", "application/pdf", f)

		req := httptest.NewRequest(http.MethodDelete, "/v1/host/attachments/"+done.AttachmentID, nil)
		first := env.do(req)
		if first.Code != http.StatusNoContent {
			t.Fatalf("first delete status = %d; body=%s", first.Code, first.Body.String())
		}
		assertRateLimitHeaders(t, first, 1, 0, rateLimitWindowReset(env))

		req = httptest.NewRequest(http.MethodDelete, "/v1/host/attachments/"+done.AttachmentID, nil)
		second := env.do(req)
		assertRateLimitedResponse(t, env, second, 1, 0)
	})
}

func TestUploadRateLimitsAreIndependentPerDimension(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	const (
		userC = "019a0000-0000-7000-8000-000000000007"
		userD = "019a0000-0000-7000-8000-000000000008"
		userE = "019a0000-0000-7000-8000-00000000000e"
	)

	// Server 10, channel 4, user 1 per minute. Rejected requests still count
	// against the other dimensions, so the channel bucket includes the
	// user-rejected retry.
	env := newRateLimitEnv(t, rateLimitOptions{uploadServer: 10, uploadChannel: 4, uploadUser: 1}, nil)
	create := func(channelID, userID string) *httptest.ResponseRecorder {
		token := env.token(func(c *uploadClaims) {
			c.ChannelID = channelID
			c.UserID = userID
		})
		return env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
	}

	// 1. user A in channel A consumes their own user bucket (1/1).
	rec := create(testChannelID, testUserID)
	if rec.Code != http.StatusCreated {
		t.Fatalf("user A #1 status = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))

	// 2. user A again is rejected by the user bucket; effective headers come
	// from the rejecting dimension (limit 1, not channel 3 or server 10).
	rec = create(testChannelID, testUserID)
	assertRateLimitedResponse(t, env, rec, 1, 0)

	// 3. A different user in the same channel is allowed: user A's exhaustion
	// does not block user B.
	rec = create(testChannelID, testOtherUserID)
	if rec.Code != http.StatusCreated {
		t.Fatalf("user B status = %d; body=%s", rec.Code, rec.Body.String())
	}

	// 4. A third distinct user in channel A is still allowed (channel 4/4:
	// step 1, the user-rejected step 2, step 3 and this one).
	rec = create(testChannelID, userC)
	if rec.Code != http.StatusCreated {
		t.Fatalf("user C status = %d; body=%s", rec.Code, rec.Body.String())
	}

	// 5. A fourth user in channel A is rejected by the channel bucket, whose
	// limit is reported in the headers.
	rec = create(testChannelID, userD)
	assertRateLimitedResponse(t, env, rec, 4, 0)

	// 6. A fresh user E in channel B is allowed: channel A's exhaustion does
	// not block channel B (user D was already counted by the rejected retry).
	rec = create(testOtherChannelID, userE)
	if rec.Code != http.StatusCreated {
		t.Fatalf("user D in channel B status = %d; body=%s", rec.Code, rec.Body.String())
	}
}

func TestUploadServerRateLimitSpansChannelsAndUsers(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	const (
		userC = "019a0000-0000-7000-8000-000000000007"
		userD = "019a0000-0000-7000-8000-000000000008"
	)
	env := newRateLimitEnv(t, rateLimitOptions{uploadServer: 2, uploadChannel: 10, uploadUser: 10}, nil)
	create := func(channelID, userID string) *httptest.ResponseRecorder {
		token := env.token(func(c *uploadClaims) {
			c.ChannelID = channelID
			c.UserID = userID
		})
		return env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
	}

	if rec := create(testChannelID, testUserID); rec.Code != http.StatusCreated {
		t.Fatalf("first server request status = %d; body=%s", rec.Code, rec.Body.String())
	}
	if rec := create(testOtherChannelID, testOtherUserID); rec.Code != http.StatusCreated {
		t.Fatalf("second server request status = %d; body=%s", rec.Code, rec.Body.String())
	}
	// Fresh channel and user are still blocked by the server-wide bucket.
	rec := create(testChannelID, userC)
	assertRateLimitedResponse(t, env, rec, 2, 0)
	// And the block is server-wide, so another fresh user/channel is blocked too.
	rec = create(testOtherChannelID, userD)
	assertRateLimitedResponse(t, env, rec, 2, 0)
}

func TestDownloadRateLimitsUseAccessRequestDimensions(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	const (
		channelB = "019a0000-0000-7000-8000-000000000009"
		userC    = "019a0000-0000-7000-8000-000000000007"
		userD    = "019a0000-0000-7000-8000-000000000008"
		userE    = "019a0000-0000-7000-8000-00000000000e"
	)

	newDynamicEnv := func(opts rateLimitOptions) (*testEnv, string, func(channelID, userID string)) {
		var mu sync.Mutex
		channelID, userID := testChannelID, testUserID
		set := func(ch, user string) {
			mu.Lock()
			defer mu.Unlock()
			channelID, userID = ch, user
		}
		env := newRateLimitEnv(t, opts, func(cfg *Config) {
			cfg.AttachmentPolicy = policyFunc(func(ctx context.Context, op filetransfer.Operation, attachmentID, _ string) (filetransfer.AccessRequest, error) {
				mu.Lock()
				ch, user := channelID, userID
				mu.Unlock()
				return filetransfer.AccessRequest{
					Operation:    op,
					AttachmentID: attachmentID,
					ServerID:     testServerID,
					ChannelID:    ch,
					UploaderID:   user,
				}, nil
			})
		})
		done := env.uploadTestFile(env.token(nil), "a.pdf", "application/pdf", f)
		return env, "/v1/host/attachments/" + done.AttachmentID, set
	}

	t.Run("channel and user dimensions are independent", func(t *testing.T) {
		// Channel limit 4 counts every request, including the user-rejected retry.
		env, path, setAccess := newDynamicEnv(rateLimitOptions{downloadServer: 10, downloadChannel: 4, downloadUser: 1})
		get := func() *httptest.ResponseRecorder {
			return env.do(httptest.NewRequest(http.MethodGet, path, nil))
		}

		// 1. user A in channel A consumes their user bucket (1/1).
		setAccess(testChannelID, testUserID)
		rec := get()
		if rec.Code != http.StatusOK {
			t.Fatalf("user A #1 status = %d; body=%s", rec.Code, rec.Body.String())
		}
		assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))

		// 2. the same user is rejected by the user bucket.
		rec = get()
		assertRateLimitedResponse(t, env, rec, 1, 0)

		// 3. another user in the same channel is allowed (channel count 3/4).
		setAccess(testChannelID, testOtherUserID)
		rec = get()
		if rec.Code != http.StatusOK {
			t.Fatalf("user B status = %d; body=%s", rec.Code, rec.Body.String())
		}

		// 4. a third user in channel A is still allowed (channel 4/4).
		setAccess(testChannelID, userC)
		rec = get()
		if rec.Code != http.StatusOK {
			t.Fatalf("user C status = %d; body=%s", rec.Code, rec.Body.String())
		}

		// 5. another fresh user D in channel A is rejected by the channel bucket
		// now that channel A is exhausted.
		setAccess(testChannelID, userD)
		rec = get()
		assertRateLimitedResponse(t, env, rec, 4, 0)

		// 6. a fresh user E in channel B is allowed: channel A's bucket does not
		// block channel B.
		setAccess(channelB, userE)
		rec = get()
		if rec.Code != http.StatusOK {
			t.Fatalf("user C in channel B status = %d; body=%s", rec.Code, rec.Body.String())
		}
	})

	t.Run("server dimension spans channels and users", func(t *testing.T) {
		env, path, setAccess := newDynamicEnv(rateLimitOptions{downloadServer: 2, downloadChannel: 10, downloadUser: 10})
		get := func() *httptest.ResponseRecorder {
			return env.do(httptest.NewRequest(http.MethodGet, path, nil))
		}

		setAccess(testChannelID, testUserID)
		if rec := get(); rec.Code != http.StatusOK {
			t.Fatalf("first download status = %d; body=%s", rec.Code, rec.Body.String())
		}
		setAccess(channelB, testOtherUserID)
		if rec := get(); rec.Code != http.StatusOK {
			t.Fatalf("second download status = %d; body=%s", rec.Code, rec.Body.String())
		}
		setAccess(testChannelID, userC)
		rec := get()
		assertRateLimitedResponse(t, env, rec, 2, 0)
	})
}

func TestDownloadServerRateLimitFallsBackToHostServer(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	// Policy only returns the operation and attachment ID, leaving all
	// dimensions empty; the server dimension must still count against the
	// host's bound server ID.
	env := newRateLimitEnv(t, rateLimitOptions{downloadServer: 1}, func(cfg *Config) {
		cfg.AttachmentPolicy = allowPolicy()
	})
	done := env.uploadTestFile(env.token(nil), "a.pdf", "application/pdf", f)
	path := "/v1/host/attachments/" + done.AttachmentID

	rec := env.do(httptest.NewRequest(http.MethodGet, path, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("first download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))

	rec = env.do(httptest.NewRequest(http.MethodGet, path, nil))
	assertRateLimitedResponse(t, env, rec, 1, 0)
}

func TestDownloadRateLimitWindowResetRestoresAccess(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	env := newRateLimitEnv(t, rateLimitOptions{downloadUser: 1}, func(cfg *Config) {
		cfg.AttachmentPolicy = rateLimitFullAccessPolicy()
	})
	done := env.uploadTestFile(env.token(nil), "a.pdf", "application/pdf", f)
	path := "/v1/host/attachments/" + done.AttachmentID

	if rec := env.do(httptest.NewRequest(http.MethodGet, path, nil)); rec.Code != http.StatusOK {
		t.Fatalf("first download status = %d", rec.Code)
	}
	if rec := env.do(httptest.NewRequest(http.MethodGet, path, nil)); rec.Code != http.StatusTooManyRequests {
		t.Fatalf("second download status = %d, want 429", rec.Code)
	}
	env.clock.Advance(time.Minute)
	rec := env.do(httptest.NewRequest(http.MethodGet, path, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("download after reset status = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))
}

func TestUploadAndDownloadRateLimitsAreIndependent(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	// Upload user bucket allows the three upload calls (create/put/complete);
	// download user bucket allows a single download.
	env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 3, downloadUser: 1}, func(cfg *Config) {
		cfg.AttachmentPolicy = rateLimitFullAccessPolicy()
	})
	token := env.token(nil)
	session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)
	env.mustPutChunk(token, session.UploadSessionID, 0, f.chunks[0], f.hashes[0])
	done := env.mustComplete(token, newTestUUID(t), session.UploadSessionID, "a.pdf", "application/pdf", f)
	path := "/v1/host/attachments/" + done.AttachmentID

	// Upload side is exhausted; download side is untouched and succeeds once.
	rec := env.do(httptest.NewRequest(http.MethodGet, path, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("first download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))

	rec = env.do(httptest.NewRequest(http.MethodGet, path, nil))
	assertRateLimitedResponse(t, env, rec, 1, 0)

	// Upload side is still limited with its own (limit 3) bucket.
	sessionListReq := httptest.NewRequest(http.MethodGet, "/v1/host/uploads/"+session.UploadSessionID, nil)
	sessionListReq.Header.Set("Authorization", "Bearer "+token)
	rec = env.do(sessionListReq)
	// The session is completed; the limiter must reject before the engine can
	// answer, reporting the upload bucket's limit of 3.
	assertRateLimitedResponse(t, env, rec, 3, 0)

	env.clock.Advance(time.Minute)
	if rec := env.do(httptest.NewRequest(http.MethodGet, path, nil)); rec.Code != http.StatusOK {
		t.Fatalf("download after reset status = %d", rec.Code)
	}
	sessionListReq = httptest.NewRequest(http.MethodGet, "/v1/host/uploads/"+session.UploadSessionID, nil)
	sessionListReq.Header.Set("Authorization", "Bearer "+token)
	if rec := env.do(sessionListReq); rec.Code != http.StatusOK {
		t.Fatalf("upload GET after reset status = %d; body=%s", rec.Code, rec.Body.String())
	}
}

func TestRateLimit429SkipsIdempotencyAndSessionMutation(t *testing.T) {
	f := newTestFile(8, testChunkSize)

	t.Run("create idempotency untouched", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
		token := env.token(nil)
		idem := newTestUUID(t)
		first := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, idem, createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		if first.Code != http.StatusCreated {
			t.Fatalf("first create status = %d; body=%s", first.Code, first.Body.String())
		}
		var created filetransfer.UploadSession
		decodeStrictJSON(t, first.Body.Bytes(), &created)

		// Rejected request with a fresh Idempotency-Key and different payload;
		// must not be cached and must not read the body.
		body := createBody("b.pdf", "application/pdf", f.total, f.sha256Hex)
		reader := &countingReader{remaining: int64(len(body))}
		req := httptest.NewRequest(http.MethodPost, "/v1/host/uploads", reader)
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Idempotency-Key", newTestUUID(t))
		rec := env.do(req)
		assertRateLimitedResponse(t, env, rec, 1, 0)
		if reader.read != 0 {
			t.Fatalf("429 read %d body bytes", reader.read)
		}

		// After the window resets, the original Idempotency-Key still replays its
		// original session (the 429 did not disturb the cache).
		env.clock.Advance(time.Minute)
		replay := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, idem, createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		if replay.Code != http.StatusCreated {
			t.Fatalf("replay status = %d; body=%s", replay.Code, replay.Body.String())
		}
		if replay.Header().Get(headerIdempotencyReplayed) != "true" {
			t.Fatalf("replay Idempotency-Replayed = %q, want true", replay.Header().Get(headerIdempotencyReplayed))
		}
		var replayed filetransfer.UploadSession
		decodeStrictJSON(t, replay.Body.Bytes(), &replayed)
		if replayed.UploadSessionID != created.UploadSessionID {
			t.Fatalf("replayed session = %s, want %s", replayed.UploadSessionID, created.UploadSessionID)
		}

		// A fresh Idempotency-Key attempted while limited was never cached: in
		// the next window it creates a new session instead of replaying or
		// conflicting.
		env.clock.Advance(time.Minute)
		idem2 := newTestUUID(t)
		second := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, idem2, createBody("c.pdf", "application/pdf", f.total, f.sha256Hex)))
		if second.Code != http.StatusCreated {
			t.Fatalf("post-reset create status = %d; body=%s", second.Code, second.Body.String())
		}
		if second.Header().Get(headerIdempotencyReplayed) != "" {
			t.Fatal("fresh Idempotency-Key after 429 was unexpectedly cached")
		}
	})

	t.Run("chunk upload leaves session unchanged", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
		token := env.token(nil)
		session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)

		chunk := f.chunks[0]
		reader := &countingReader{remaining: int64(len(chunk))}
		req := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), reader)
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("X-Chunk-Sha256", f.hashes[0])
		rec := env.do(req)
		assertRateLimitedResponse(t, env, rec, 1, 0)
		if reader.read != 0 {
			t.Fatalf("429 PUT read %d bytes", reader.read)
		}
		state, err := env.engine.GetSession(context.Background(), session.UploadSessionID)
		if err != nil {
			t.Fatalf("GetSession: %v", err)
		}
		if state.Status != "active" || state.UploadedBytes != 0 || len(state.ReceivedChunkIndexes) != 0 {
			t.Fatalf("429 mutated session: %+v", state)
		}

		// After the window resets the same chunk upload succeeds.
		env.clock.Advance(time.Minute)
		result := env.mustPutChunk(token, session.UploadSessionID, 0, chunk, f.hashes[0])
		if result.UploadedBytes != int64(len(chunk)) {
			t.Fatalf("uploaded bytes after reset = %d", result.UploadedBytes)
		}
	})
}

func TestAuthFailuresUseSentinelHeadersAndDoNotConsumeQuota(t *testing.T) {
	f := newTestFile(8, testChunkSize)

	t.Run("upload auth failures", func(t *testing.T) {
		env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
		token := env.token(nil)

		// Missing credentials.
		rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", "", newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
		assertRateLimitHeaders(t, rec, 0, 0, 0)

		// Malformed scheme.
		req := httptest.NewRequest(http.MethodPost, "/v1/host/uploads", bytes.NewReader(createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		req.Header.Set("Authorization", "Basic abc")
		rec = env.do(req)
		assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
		assertRateLimitHeaders(t, rec, 0, 0, 0)

		// Token bound to another server.
		wrongServer := env.token(func(c *uploadClaims) { c.ServerID = testOtherServerID })
		rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", wrongServer, newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		assertAPIError(t, rec, http.StatusForbidden, "forbidden")
		assertRateLimitHeaders(t, rec, 0, 0, 0)

		// Expired token.
		now := env.clock.Now().UTC().Unix()
		expired := env.token(func(c *uploadClaims) {
			c.Iat = now - 120
			c.Exp = now - 1
		})
		rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", expired, newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		assertAPIError(t, rec, http.StatusUnauthorized, "expired")
		assertRateLimitHeaders(t, rec, 0, 0, 0)

		// None of the failures consumed the user's single request allowance.
		rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		if rec.Code != http.StatusCreated {
			t.Fatalf("valid create after auth failures status = %d; body=%s", rec.Code, rec.Body.String())
		}
		assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))

		// The allowance is now really spent.
		rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		assertRateLimitedResponse(t, env, rec, 1, 0)
	})

	t.Run("upload secret unconfigured", func(t *testing.T) {
		clock := newFakeClock()
		engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: t.TempDir(), Clock: clock.Now})
		if err != nil {
			t.Fatalf("NewEngine: %v", err)
		}
		env := newTestEnvFrom(t, clock, engine, t.TempDir(), "", func(cfg *Config) {
			cfg.UploadUserRequestsPerMinute = 1
		})
		rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", "", newTestUUID(t), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
		assertAPIError(t, rec, http.StatusServiceUnavailable, "service_unavailable")
		assertRateLimitHeaders(t, rec, 0, 0, 0)
	})

	t.Run("download policy failures", func(t *testing.T) {
		var calls atomic.Int64
		env := newRateLimitEnv(t, rateLimitOptions{downloadUser: 1}, func(cfg *Config) {
			cfg.AttachmentPolicy = policyFunc(func(ctx context.Context, op filetransfer.Operation, attachmentID, _ string) (filetransfer.AccessRequest, error) {
				switch calls.Add(1) {
				case 1:
					return filetransfer.AccessRequest{}, NewPolicyError("forbidden", "")
				case 2:
					return filetransfer.AccessRequest{}, NewPolicyError("unauthorized", "")
				default:
					return filetransfer.AccessRequest{
						Operation:    op,
						AttachmentID: attachmentID,
						ServerID:     testServerID,
						ChannelID:    testChannelID,
						UploaderID:   testUserID,
					}, nil
				}
			})
		})
		done := env.uploadTestFile(env.token(nil), "a.pdf", "application/pdf", f)
		path := "/v1/host/attachments/" + done.AttachmentID

		// Invalid path UUID is validated before authorization and limiter.
		rec := env.do(httptest.NewRequest(http.MethodGet, "/v1/host/attachments/not-a-uuid", nil))
		assertAPIError(t, rec, http.StatusBadRequest, "validation_error")
		assertRateLimitHeaders(t, rec, 0, 0, 0)
		if got := calls.Load(); got != 0 {
			t.Fatalf("policy called %d times for invalid path", got)
		}

		rec = env.do(httptest.NewRequest(http.MethodGet, path, nil))
		assertAPIError(t, rec, http.StatusForbidden, "forbidden")
		assertRateLimitHeaders(t, rec, 0, 0, 0)

		rec = env.do(httptest.NewRequest(http.MethodGet, path, nil))
		assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
		assertRateLimitHeaders(t, rec, 0, 0, 0)

		// Policy failures did not consume the single download allowance.
		rec = env.do(httptest.NewRequest(http.MethodGet, path, nil))
		if rec.Code != http.StatusOK {
			t.Fatalf("download after policy failures status = %d; body=%s", rec.Code, rec.Body.String())
		}
		assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))

		rec = env.do(httptest.NewRequest(http.MethodGet, path, nil))
		assertRateLimitedResponse(t, env, rec, 1, 0)
	})
}

func TestRateLimitWindowBoundariesAndRetryAfter(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 1}, nil)
	token := env.token(nil)
	session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)
	path := "/v1/host/uploads/" + session.UploadSessionID

	// The fake clock starts at 10:00:00 and create consumed the single request
	// for that window; move to the middle of the window for exact Retry-After
	// values.
	env.clock.Advance(30 * time.Second)
	rec := authGet(env, path, token)
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("status at 10:00:30 = %d, want 429", rec.Code)
	}
	assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))
	if got := rec.Header().Get(headerRetryAfter); got != "30" {
		t.Fatalf("Retry-After at 10:00:30 = %q, want 30", got)
	}

	env.clock.Advance(29 * time.Second) // 10:00:59
	rec = authGet(env, path, token)
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("status at 10:00:59 = %d, want 429", rec.Code)
	}
	if got := rec.Header().Get(headerRetryAfter); got != "1" {
		t.Fatalf("Retry-After at 10:00:59 = %q, want 1", got)
	}

	env.clock.Advance(time.Second) // 10:01:00, exactly on the boundary
	rec = authGet(env, path, token)
	if rec.Code != http.StatusOK {
		t.Fatalf("status at 10:01:00 = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertRateLimitHeaders(t, rec, 1, 0, rateLimitWindowReset(env))
	if rec.Header().Get(headerRetryAfter) != "" {
		t.Fatal("allowed response has Retry-After")
	}

	// The new window's single allowance is consumed immediately.
	rec = authGet(env, path, token)
	assertRateLimitedResponse(t, env, rec, 1, 0)
}

func TestRateLimitHeadersOnSuccessErrorAndRangeResponses(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 5, downloadUser: 10}, func(cfg *Config) {
		cfg.AttachmentPolicy = rateLimitFullAccessPolicy()
	})
	token := env.token(nil)
	done := env.uploadTestFile(token, "a.pdf", "application/pdf", f)
	path := "/v1/host/attachments/" + done.AttachmentID

	// 200 full download.
	rec := env.do(httptest.NewRequest(http.MethodGet, path, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("full download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	assertRateLimitHeaders(t, rec, 10, 9, rateLimitWindowReset(env))

	// 206 partial download.
	req := httptest.NewRequest(http.MethodGet, path, nil)
	req.Header.Set("Range", "bytes=0-3")
	rec = env.do(req)
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("range download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	if !bytes.Equal(rec.Body.Bytes(), f.chunks[0][:4]) {
		t.Fatalf("range body = %q", rec.Body.String())
	}
	if got := rec.Header().Get("Content-Range"); got != fmt.Sprintf("bytes 0-3/%d", f.total) {
		t.Fatalf("Content-Range = %q", got)
	}
	assertRateLimitHeaders(t, rec, 10, 8, rateLimitWindowReset(env))

	// 416 invalid range still counts against the bucket and carries headers
	// but never Retry-After.
	req = httptest.NewRequest(http.MethodGet, path, nil)
	req.Header.Set("Range", "bytes=999-1000")
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusRequestedRangeNotSatisfiable, "range_not_satisfiable")
	assertRateLimitHeaders(t, rec, 10, 7, rateLimitWindowReset(env))

	// 405 on a known route never reaches the limiter: sentinel headers.
	req = httptest.NewRequest(http.MethodPost, "/v1/host/uploads/"+newTestUUID(t), nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rec = env.do(req)
	if rec.Code != http.StatusMethodNotAllowed {
		t.Fatalf("405 status = %d", rec.Code)
	}
	assertRateLimitHeaders(t, rec, 0, 0, 0)

	// 400 validation after authentication and rate limiting reports the real
	// bucket (limit 5, one consumed) and no Retry-After.
	rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, "not-a-uuid", createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)))
	assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
	// uploadTestFile consumed three requests (create/put/complete) and this
	// header validation failure is the fourth, leaving one of five.
	assertRateLimitHeaders(t, rec, 5, 1, rateLimitWindowReset(env))
}

func TestRateLimit413ResponseCarriesBucketHeaders(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 5}, nil)
	token := env.token(nil)

	// Content-Length above MaxRequestBytes is rejected after the limiter (and
	// before reading the body), so the bucket is consumed and reported.
	body := append(bytes.Repeat([]byte(" "), defaultMaxRequestBytes+10), createBody("a.pdf", "application/pdf", f.total, f.sha256Hex)...)
	req := httptest.NewRequest(http.MethodPost, "/v1/host/uploads", &countingReader{remaining: int64(len(body))})
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Idempotency-Key", newTestUUID(t))
	rec := env.do(req)
	assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
	assertRateLimitHeaders(t, rec, 5, 4, rateLimitWindowReset(env))
}

func TestConcurrentUploadRequestsRespectLimit(t *testing.T) {
	f := newTestFile(8, testChunkSize)
	env := newRateLimitEnv(t, rateLimitOptions{uploadUser: 5}, nil)
	token := env.token(nil)
	session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)
	// create consumed one of the five allowances; four GETs may pass.
	const workers = 40
	var allowed atomic.Int64
	var limited atomic.Int64
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			rec := authGet(env, "/v1/host/uploads/"+session.UploadSessionID, token)
			switch rec.Code {
			case http.StatusOK:
				allowed.Add(1)
			case http.StatusTooManyRequests:
				limited.Add(1)
				if rec.Header().Get(headerRetryAfter) == "" {
					t.Errorf("429 without Retry-After")
				}
			default:
				t.Errorf("unexpected status %d: %s", rec.Code, rec.Body.String())
			}
		}()
	}
	wg.Wait()
	if got := allowed.Load(); got != 4 {
		t.Fatalf("allowed = %d, want 4", got)
	}
	if got := limited.Load(); got != workers-4 {
		t.Fatalf("limited = %d, want %d", got, workers-4)
	}
}

func TestRateLimit429TakesPrecedenceOverBandwidthShaping(t *testing.T) {
	f := newTestFile(200, testChunkSize)
	clock := newFakeClock()
	root := t.TempDir()
	engine, err := filetransfer.NewEngine(filetransfer.Config{RootDir: root, Clock: clock.Now})
	if err != nil {
		t.Fatalf("NewEngine: %v", err)
	}
	var waitsMu sync.Mutex
	waits := 0
	env := newTestEnvFrom(t, clock, engine, root, testUploadSecret, func(cfg *Config) {
		cfg.UploadBytesPerSecond = 32
		cfg.UploadUserRequestsPerMinute = 2
		cfg.BandwidthWait = func(ctx context.Context, d time.Duration) error {
			if err := ctx.Err(); err != nil {
				return err
			}
			waitsMu.Lock()
			waits++
			waitsMu.Unlock()
			clock.Advance(d)
			return nil
		}
	})
	token := env.token(nil)
	session := env.mustCreate(token, newTestUUID(t), "a.pdf", "application/pdf", f)
	chunk := f.chunks[0]
	req := httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), bytes.NewReader(chunk))
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Chunk-Sha256", f.hashes[0])
	first := env.do(req)
	if first.Code != http.StatusOK {
		t.Fatalf("first throttled PUT status = %d; body=%s", first.Code, first.Body.String())
	}
	assertRateLimitHeaders(t, first, 2, 0, rateLimitWindowReset(env))
	waitsMu.Lock()
	waitsAfterFirst := waits
	waitsMu.Unlock()
	if waitsAfterFirst == 0 {
		t.Fatal("first PUT did not exercise bandwidth shaping")
	}

	// The second PUT is over the request-rate limit; it must be rejected before
	// reading the body or entering bandwidth shaping.
	reader := &countingReader{remaining: int64(len(chunk))}
	req = httptest.NewRequest(http.MethodPut, env.chunkURL(session.UploadSessionID, 0), reader)
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Chunk-Sha256", f.hashes[0])
	rec := env.do(req)
	assertRateLimitedResponse(t, env, rec, 2, 0)
	if reader.read != 0 {
		t.Fatalf("429 PUT read %d bytes", reader.read)
	}
	waitsMu.Lock()
	waitsAfterLimited := waits
	waitsMu.Unlock()
	if waitsAfterLimited != waitsAfterFirst {
		t.Fatalf("429 PUT invoked bandwidth wait %d extra times", waitsAfterLimited-waitsAfterFirst)
	}
}
