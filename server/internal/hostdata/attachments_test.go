package hostdata

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"sync"
	"testing"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

func TestNilAttachmentPolicyFailsClosed(t *testing.T) {
	env := newTestEnv(t, nil) // AttachmentPolicy nil
	token := env.token(nil)
	f := newTestFile(testChunkSize+32, testChunkSize)
	complete := env.uploadTestFile(token, "note.txt", "text/plain", f)
	path := "/v1/host/attachments/" + complete.AttachmentID

	for _, method := range []string{http.MethodGet, http.MethodDelete} {
		rec := env.do(env.jsonRequest(method, path, "", "", nil))
		assertAPIError(t, rec, http.StatusForbidden, "forbidden")
		env.assertNoLeak(rec, token)

		req := env.jsonRequest(method, path, "", "", nil)
		req.Header.Set("Authorization", "Bearer some-session-token")
		rec = env.do(req)
		assertAPIError(t, rec, http.StatusForbidden, "forbidden")
		env.assertNoLeak(rec, token)
	}

	// The attachment must still exist: a policy-backed download succeeds.
	allowEnv := &testEnv{t: t, handler: nil, engine: env.engine, clock: env.clock, root: env.root, secret: env.secret, serverID: env.serverID}
	allowEnv.handler = mustHandler(t, allowEnv, func(cfg *Config) { cfg.AttachmentPolicy = allowPolicy() })
	rec := allowEnv.do(allowEnv.jsonRequest(http.MethodGet, path, "", "", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("attachment was removed despite nil policy: status=%d body=%s", rec.Code, rec.Body.String())
	}
}

func mustHandler(t *testing.T, env *testEnv, mutate func(*Config)) http.Handler {
	t.Helper()
	cfg := Config{
		Engine:            env.engine,
		ServerID:          env.serverID,
		UploadTokenSecret: env.secret,
		Clock:             env.clock.Now,
	}
	if mutate != nil {
		mutate(&cfg)
	}
	h, err := NewHandler(cfg)
	if err != nil {
		t.Fatalf("NewHandler: %v", err)
	}
	return h
}

func TestAttachmentPolicyAuthenticationAndAuthorization(t *testing.T) {
	const sessionToken = "session-token-for-tests"
	var mu sync.Mutex
	var calls []struct {
		op   filetransfer.Operation
		id   string
		auth string
	}
	policy := policyFunc(func(ctx context.Context, op filetransfer.Operation, attachmentID, authorization string) (filetransfer.AccessRequest, error) {
		mu.Lock()
		calls = append(calls, struct {
			op   filetransfer.Operation
			id   string
			auth string
		}{op, attachmentID, authorization})
		mu.Unlock()
		if authorization == "Bearer "+sessionToken {
			return filetransfer.AccessRequest{Operation: op, AttachmentID: attachmentID, ServerID: testServerID, UploaderID: testUserID}, nil
		}
		return filetransfer.AccessRequest{}, NewPolicyError("unauthorized", "Authentication required")
	})
	env := newTestEnv(t, func(cfg *Config) { cfg.AttachmentPolicy = policy })
	uploadToken := env.token(nil)
	f := newTestFile(testChunkSize+32, testChunkSize)
	complete := env.uploadTestFile(uploadToken, "note.txt", "text/plain", f)
	path := "/v1/host/attachments/" + complete.AttachmentID

	// Missing credentials reach the policy and map to unauthorized.
	rec := env.do(env.jsonRequest(http.MethodGet, path, "", "", nil))
	assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")

	// Credentials are passed verbatim to the policy; allowed download streams.
	req := env.jsonRequest(http.MethodGet, path, "", "", nil)
	req.Header.Set("Authorization", "Bearer "+sessionToken)
	req.Header.Set("Range", "bytes=0-3")
	rec = env.do(req)
	if rec.Code != http.StatusPartialContent {
		t.Fatalf("authorized range download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	if rec.Body.String() != string(f.chunks[0][:4]) {
		t.Fatalf("range body = %q, want %q", rec.Body.String(), string(f.chunks[0][:4]))
	}

	// DELETE also goes through the policy; missing auth is 401, authorized 204.
	rec = env.do(env.jsonRequest(http.MethodDelete, path, "", "", nil))
	assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
	req = env.jsonRequest(http.MethodDelete, path, "", "", nil)
	req.Header.Set("Authorization", "Bearer "+sessionToken)
	rec = env.do(req)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("authorized delete status = %d; body=%s", rec.Code, rec.Body.String())
	}
	if rec.Body.Len() != 0 {
		t.Fatalf("204 body = %q", rec.Body.String())
	}
	assertStandardHeaders(t, rec)

	// After deletion the engine reports not_found even though the policy allows.
	req = env.jsonRequest(http.MethodGet, path, "", "", nil)
	req.Header.Set("Authorization", "Bearer "+sessionToken)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusNotFound, "not_found")

	// Duplicate Authorization headers are not passed as credentials.
	rec = env.do(env.jsonRequest(http.MethodGet, path, "", "", nil))
	assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")
	req = env.jsonRequest(http.MethodGet, path, "", "", nil)
	req.Header.Add("Authorization", "Bearer "+sessionToken)
	req.Header.Add("Authorization", "Bearer "+sessionToken)
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusUnauthorized, "unauthorized")

	mu.Lock()
	defer mu.Unlock()
	if len(calls) < 4 {
		t.Fatalf("policy calls = %d, want at least 4", len(calls))
	}
	for _, call := range calls {
		if call.id != complete.AttachmentID {
			t.Fatalf("policy attachment id = %q, want %q", call.id, complete.AttachmentID)
		}
		if call.op != filetransfer.OpDownload && call.op != filetransfer.OpDelete {
			t.Fatalf("policy op = %q", call.op)
		}
	}
	if calls[0].auth != "" || calls[1].auth != "Bearer "+sessionToken {
		t.Fatalf("policy auth values = %q, %q", calls[0].auth, calls[1].auth)
	}
	if calls[2].op != filetransfer.OpDelete || calls[3].op != filetransfer.OpDelete {
		t.Fatalf("policy delete ops = %q, %q", calls[2].op, calls[3].op)
	}
}

func TestAttachmentPolicyAccessRequestReachesEngine(t *testing.T) {
	clock := newFakeClock()
	root := t.TempDir()
	var mu sync.Mutex
	var seen []filetransfer.AccessRequest
	engine, err := filetransfer.NewEngine(filetransfer.Config{
		RootDir: root,
		Clock:   clock.Now,
		Authorize: func(ctx context.Context, req filetransfer.AccessRequest) error {
			if req.Operation == filetransfer.OpDownload || req.Operation == filetransfer.OpDelete {
				access, ok := AccessRequestFromContext(ctx)
				if !ok {
					return errors.New("missing policy access request in context")
				}
				mu.Lock()
				seen = append(seen, access)
				mu.Unlock()
			}
			return nil
		},
	})
	if err != nil {
		t.Fatalf("filetransfer.NewEngine: %v", err)
	}
	policy := policyFunc(func(ctx context.Context, op filetransfer.Operation, attachmentID, authorization string) (filetransfer.AccessRequest, error) {
		return filetransfer.AccessRequest{
			Operation:    op,
			AttachmentID: attachmentID,
			ServerID:     "policy-server",
			UploaderID:   "policy-uploader",
		}, nil
	})
	env := newTestEnvFrom(t, clock, engine, root, testUploadSecret, func(cfg *Config) { cfg.AttachmentPolicy = policy })
	token := env.token(nil)
	f := newTestFile(testChunkSize+8, testChunkSize)
	complete := env.uploadTestFile(token, "note.txt", "text/plain", f)
	path := "/v1/host/attachments/" + complete.AttachmentID

	rec := env.do(env.jsonRequest(http.MethodGet, path, "", "", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("download status = %d; body=%s", rec.Code, rec.Body.String())
	}
	rec = env.do(env.jsonRequest(http.MethodDelete, path, "", "", nil))
	if rec.Code != http.StatusNoContent {
		t.Fatalf("delete status = %d; body=%s", rec.Code, rec.Body.String())
	}
	mu.Lock()
	defer mu.Unlock()
	if len(seen) != 2 {
		t.Fatalf("engine saw %d policy access requests, want 2", len(seen))
	}
	if seen[0].Operation != filetransfer.OpDownload || seen[0].ServerID != "policy-server" || seen[0].AttachmentID != complete.AttachmentID {
		t.Fatalf("download access request = %+v", seen[0])
	}
	if seen[1].Operation != filetransfer.OpDelete || seen[1].ServerID != "policy-server" {
		t.Fatalf("delete access request = %+v", seen[1])
	}
	// AccessRequestFromContext on a nil/background context is safe.
	if _, ok := AccessRequestFromContext(nil); ok {
		t.Fatal("nil context must not report an access request")
	}
	if _, ok := AccessRequestFromContext(context.Background()); ok {
		t.Fatal("background context must not report an access request")
	}
}

func TestAttachmentInvalidPath(t *testing.T) {
	env := newTestEnv(t, func(cfg *Config) { cfg.AttachmentPolicy = allowPolicy() })
	for _, method := range []string{http.MethodGet, http.MethodDelete} {
		rec := env.do(env.jsonRequest(method, "/v1/host/attachments/not-a-uuid", "", "", nil))
		assertValidationField(t, rec, "path.attachmentId")

		rec = env.do(env.jsonRequest(method, "/v1/host/attachments/"+strings.Repeat("A", 36), "", "", nil))
		assertValidationField(t, rec, "path.attachmentId")

		rec = env.do(env.jsonRequest(method, "/v1/host/attachments/..%2F..%2Fsecret", "", "", nil))
		assertAPIError(t, rec, http.StatusNotFound, "not_found")
	}
}

func TestAttachmentPolicyErrorMapping(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+8, testChunkSize)
	complete := env.uploadTestFile(token, "note.txt", "text/plain", f)
	path := "/v1/host/attachments/" + complete.AttachmentID

	cases := []struct {
		name     string
		err      error
		wantCode int
		wantText string
	}{
		{"policy unauthorized", NewPolicyError("unauthorized", "Authentication required"), http.StatusUnauthorized, "unauthorized"},
		{"policy expired", NewPolicyError("expired", "Session expired"), http.StatusUnauthorized, "expired"},
		{"policy forbidden", NewPolicyError("forbidden", "No access"), http.StatusForbidden, "forbidden"},
		{"policy not found", NewPolicyError("not_found", "Attachment not found"), http.StatusNotFound, "not_found"},
		{"policy unavailable", NewPolicyError("service_unavailable", "Unavailable"), http.StatusServiceUnavailable, "service_unavailable"},
		{"policy unknown code fails closed", NewPolicyError("made_up", "x"), http.StatusForbidden, "forbidden"},
		{"generic error fails closed", errors.New("policy bug: " + testUploadSecret), http.StatusForbidden, "forbidden"},
		{"engine forbidden", filetransfer.ErrForbidden, http.StatusForbidden, "forbidden"},
		{"engine internal redacted", &filetransfer.Error{Code: filetransfer.CodeInternalError, Message: "open C:\\secret\\file: " + testUploadSecret}, http.StatusInternalServerError, "internal_error"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			e := *env
			e.t = t
			e.handler = mustHandler(t, env, func(cfg *Config) {
				cfg.AttachmentPolicy = policyFunc(func(ctx context.Context, op filetransfer.Operation, attachmentID, authorization string) (filetransfer.AccessRequest, error) {
					return filetransfer.AccessRequest{}, tc.err
				})
			})
			rec := e.do(e.jsonRequest(http.MethodGet, path, "", "", nil))
			assertAPIError(t, rec, tc.wantCode, tc.wantText)
			e.assertNoLeak(rec, testUploadSecret)
			if strings.Contains(rec.Body.String(), "secret") {
				t.Fatalf("policy error leaked details: %s", rec.Body.String())
			}
		})
	}
}
