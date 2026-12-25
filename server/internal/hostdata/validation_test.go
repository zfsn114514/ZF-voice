package hostdata

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/zfsn114514/ZF-voice/server/internal/filetransfer"
)

func assertValidationField(t *testing.T, rec *httptest.ResponseRecorder, field string) decodedErrorEnvelope {
	t.Helper()
	env := assertAPIError(t, rec, http.StatusBadRequest, "validation_error")
	if got := env.Error.Details["field"]; got != field {
		t.Fatalf("details.field = %q, want %q (details=%v)", got, field, env.Error.Details)
	}
	return env
}

func marshalObject(t *testing.T, fields map[string]any) []byte {
	t.Helper()
	data, err := json.Marshal(fields)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	return data
}

func TestCreateRequestValidation(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	key := newTestUUID(t)
	validSHA := strings.Repeat("a", 64)

	base := func() map[string]any {
		return map[string]any{
			"filename":   "report.pdf",
			"mimeType":   "application/pdf",
			"totalBytes": 1024,
			"sha256Hex":  validSHA,
		}
	}
	send := func(body []byte) *httptest.ResponseRecorder {
		return env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, key, body))
	}

	t.Run("unknown field", func(t *testing.T) {
		fields := base()
		fields["extra"] = true
		rec := send(marshalObject(t, fields))
		env := assertValidationField(t, rec, "body.extra")
		if env.Error.Details["reason"] != "is not a known field" {
			t.Fatalf("reason = %q", env.Error.Details["reason"])
		}
	})
	t.Run("malformed json", func(t *testing.T) {
		rec := send([]byte(`{"filename":`))
		assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
	})
	t.Run("empty body is missing fields", func(t *testing.T) {
		rec := send(nil)
		assertValidationField(t, rec, "body.filename")
	})
	t.Run("non object json", func(t *testing.T) {
		for _, body := range [][]byte{[]byte(`[]`), []byte(`null`), []byte(`"x"`), []byte(`42`)} {
			rec := send(body)
			env := assertValidationField(t, rec, "body")
			if env.Error.Details["reason"] != "must be a JSON object" {
				t.Fatalf("reason = %q", env.Error.Details["reason"])
			}
		}
	})
	t.Run("missing required fields", func(t *testing.T) {
		for _, field := range []string{"filename", "mimeType", "totalBytes", "sha256Hex"} {
			fields := base()
			delete(fields, field)
			rec := send(marshalObject(t, fields))
			env := assertValidationField(t, rec, "body."+field)
			if env.Error.Details["reason"] != "is required" {
				t.Fatalf("%s reason = %q, want is required", field, env.Error.Details["reason"])
			}
		}
	})
	t.Run("null is treated as missing", func(t *testing.T) {
		for _, field := range []string{"filename", "mimeType", "totalBytes", "sha256Hex"} {
			fields := base()
			fields[field] = nil
			rec := send(marshalObject(t, fields))
			assertValidationField(t, rec, "body."+field)
		}
	})
	t.Run("wrong types", func(t *testing.T) {
		fields := base()
		fields["totalBytes"] = "1024"
		rec := send(marshalObject(t, fields))
		env := assertValidationField(t, rec, "body.totalBytes")
		if env.Error.Details["reason"] != "must be an integer" {
			t.Fatalf("reason = %q", env.Error.Details["reason"])
		}

		fields = base()
		fields["totalBytes"] = 1.5
		rec = send(marshalObject(t, fields))
		assertValidationField(t, rec, "body.totalBytes")

		fields = base()
		fields["filename"] = 5
		rec = send(marshalObject(t, fields))
		env = assertValidationField(t, rec, "body.filename")
		if env.Error.Details["reason"] != "must be a string" {
			t.Fatalf("reason = %q", env.Error.Details["reason"])
		}
	})
	t.Run("invalid sha256", func(t *testing.T) {
		for _, bad := range []string{"", "abc", strings.Repeat("A", 64), strings.Repeat("a", 63), strings.Repeat("a", 65), strings.Repeat("g", 64)} {
			fields := base()
			fields["sha256Hex"] = bad
			rec := send(marshalObject(t, fields))
			assertValidationField(t, rec, "body.sha256Hex")
		}
	})
	t.Run("empty filename and mime", func(t *testing.T) {
		fields := base()
		fields["filename"] = ""
		rec := send(marshalObject(t, fields))
		assertValidationField(t, rec, "body.filename")
		fields = base()
		fields["mimeType"] = ""
		rec = send(marshalObject(t, fields))
		assertValidationField(t, rec, "body.mimeType")
	})
	t.Run("path traversal filename", func(t *testing.T) {
		for _, bad := range []string{"../secret.pdf", `..\secret.pdf`, "/etc/passwd.pdf", `C:\temp\a.pdf`, "CON.pdf", "a/b.pdf", "bad\x00name.pdf"} {
			fields := base()
			fields["filename"] = bad
			rec := send(marshalObject(t, fields))
			assertAPIError(t, rec, http.StatusBadRequest, "validation_error")
			env.assertNoLeak(rec, token)
		}
	})
	t.Run("mime policy", func(t *testing.T) {
		fields := base()
		fields["mimeType"] = "Not A Mime"
		rec := send(marshalObject(t, fields))
		assertValidationField(t, rec, "body.mimeType")

		fields = base()
		fields["mimeType"] = "application/x-msdownload"
		rec = send(marshalObject(t, fields))
		assertAPIError(t, rec, http.StatusUnsupportedMediaType, "unsupported_media_type")

		fields = base()
		fields["filename"] = "report.txt" // extension does not match application/pdf
		rec = send(marshalObject(t, fields))
		assertAPIError(t, rec, http.StatusUnsupportedMediaType, "unsupported_media_type")
	})
	t.Run("filename length", func(t *testing.T) {
		fields := base()
		fields["filename"] = strings.Repeat("a", 252) + ".pdf"
		rec := send(marshalObject(t, fields))
		assertValidationField(t, rec, "body.filename")
	})
	t.Run("size boundaries", func(t *testing.T) {
		fields := base()
		fields["totalBytes"] = filetransfer.MaxUploadBytes + 1
		rec := send(marshalObject(t, fields))
		assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")

		fields = base()
		fields["totalBytes"] = -1
		rec = send(marshalObject(t, fields))
		assertAPIError(t, rec, http.StatusBadRequest, "validation_error")
	})
	t.Run("token maxBytes ceiling", func(t *testing.T) {
		small := env.token(func(c *uploadClaims) { c.MaxBytes = 100 })
		fields := base()
		fields["totalBytes"] = 101
		rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", small, newTestUUID(t), marshalObject(t, fields)))
		assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
	})
	t.Run("missing or invalid idempotency key", func(t *testing.T) {
		body := createBody("report.pdf", "application/pdf", 1024, validSHA)
		rec := env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, "", body))
		envErr := assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
		if envErr.Error.Details["field"] != "header.Idempotency-Key" {
			t.Fatalf("field = %q", envErr.Error.Details["field"])
		}
		rec = env.do(env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, "not-a-uuid", body))
		envErr = assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
		if envErr.Error.Details["field"] != "header.Idempotency-Key" {
			t.Fatalf("field = %q", envErr.Error.Details["field"])
		}
		req := env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), body)
		req.Header.Add("Idempotency-Key", newTestUUID(t))
		rec = env.do(req)
		assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
	})
}

func TestJSONBodyLimit(t *testing.T) {
	env := newTestEnv(t, func(cfg *Config) { cfg.MaxRequestBytes = 512 })
	token := env.token(nil)
	sha := strings.Repeat("a", 64)
	body := createBody("report.pdf", "application/pdf", 1024, sha)
	if len(body) > 512 {
		t.Fatalf("test body unexpectedly large: %d", len(body))
	}

	// Declared Content-Length over the limit is rejected early.
	req := env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), body)
	req.ContentLength = 4096
	rec := env.do(req)
	assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")

	// A lying small Content-Length still hits the streaming cap.
	padded := append(bytes.Repeat([]byte(" "), 600), body...)
	req = env.jsonRequest(http.MethodPost, "/v1/host/uploads", token, newTestUUID(t), padded)
	req.ContentLength = 10
	rec = env.do(req)
	assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
}

func TestCompleteRequestValidation(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+10, testChunkSize)
	session := env.mustCreate(token, newTestUUID(t), "note.txt", "text/plain", f)
	path := "/v1/host/uploads/" + session.UploadSessionID + "/complete"
	sha := f.sha256Hex

	base := func() map[string]any {
		return map[string]any{
			"totalBytes": f.total,
			"sha256Hex":  sha,
			"filename":   "note.txt",
			"mimeType":   "text/plain",
		}
	}
	send := func(body []byte, key string) *httptest.ResponseRecorder {
		return env.do(env.jsonRequest(http.MethodPost, path, token, key, body))
	}

	rec := send(marshalObject(t, map[string]any{"totalBytes": f.total, "sha256Hex": sha, "filename": "note.txt", "mimeType": "text/plain", "extra": 1}), newTestUUID(t))
	assertValidationField(t, rec, "body.extra")

	rec = send([]byte(`{`), newTestUUID(t))
	assertAPIError(t, rec, http.StatusBadRequest, "bad_request")

	for _, field := range []string{"totalBytes", "sha256Hex", "filename", "mimeType"} {
		fields := base()
		delete(fields, field)
		rec = send(marshalObject(t, fields), newTestUUID(t))
		env := assertValidationField(t, rec, "body."+field)
		if env.Error.Details["reason"] != "is required" {
			t.Fatalf("%s reason = %q", field, env.Error.Details["reason"])
		}
	}

	fields := base()
	fields["sha256Hex"] = "bad"
	rec = send(marshalObject(t, fields), newTestUUID(t))
	assertValidationField(t, rec, "body.sha256Hex")

	fields = base()
	fields["totalBytes"] = "1"
	rec = send(marshalObject(t, fields), newTestUUID(t))
	assertValidationField(t, rec, "body.totalBytes")

	fields = base()
	fields["filename"] = strings.Repeat("a", 256)
	rec = send(marshalObject(t, fields), newTestUUID(t))
	assertValidationField(t, rec, "body.filename")

	fields = base()
	fields["mimeType"] = "not a mime"
	rec = send(marshalObject(t, fields), newTestUUID(t))
	assertValidationField(t, rec, "body.mimeType")

	// Idempotency-Key is required for complete per contract.
	rec = send(marshalObject(t, base()), "")
	envErr := assertAPIError(t, rec, http.StatusBadRequest, "bad_request")
	if envErr.Error.Details["field"] != "header.Idempotency-Key" {
		t.Fatalf("field = %q", envErr.Error.Details["field"])
	}

	// Body limit.
	big := append(bytes.Repeat([]byte(" "), defaultMaxRequestBytes+10), marshalObject(t, base())...)
	rec = send(big, newTestUUID(t))
	assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
}

type countingReader struct {
	remaining    int64
	read         int64
	maxRequested int
}

func (r *countingReader) Read(p []byte) (int, error) {
	if len(p) > r.maxRequested {
		r.maxRequested = len(p)
	}
	if r.remaining <= 0 {
		return 0, io.EOF
	}
	n := int64(len(p))
	if n > r.remaining {
		n = r.remaining
	}
	for i := int64(0); i < n; i++ {
		p[i] = byte((r.read + i) % 251)
	}
	r.read += n
	r.remaining -= n
	return int(n), nil
}

type failOnReadReader struct {
	read bool
}

func (r *failOnReadReader) Read(p []byte) (int, error) {
	r.read = true
	return 0, io.ErrUnexpectedEOF
}

func TestChunkRequestValidation(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	f := newTestFile(testChunkSize+4096, testChunkSize)
	session := env.mustCreate(token, newTestUUID(t), "note.txt", "text/plain", f)
	chunkPath := func(index string) string {
		return "/v1/host/uploads/" + session.UploadSessionID + "/chunks/" + index
	}
	put := func(index string, body io.Reader, contentLength int64, shaHeader string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPut, chunkPath(index), body)
		req.ContentLength = contentLength
		req.Header.Set("Authorization", "Bearer "+token)
		if shaHeader != "-" {
			req.Header.Set("X-Chunk-Sha256", shaHeader)
		}
		return env.do(req)
	}

	t.Run("missing chunk sha header", func(t *testing.T) {
		reader := &failOnReadReader{}
		rec := put("0", reader, -1, "-")
		env := assertValidationField(t, rec, "header.X-Chunk-Sha256")
		if env.Error.Details["reason"] != "is required" {
			t.Fatalf("reason = %q", env.Error.Details["reason"])
		}
		if reader.read {
			t.Fatal("body must not be read when X-Chunk-Sha256 is missing")
		}
	})
	t.Run("malformed chunk sha header", func(t *testing.T) {
		for _, bad := range []string{"", "abc", strings.Repeat("A", 64), strings.Repeat("a", 63)} {
			rec := put("0", bytes.NewReader(f.chunks[0]), int64(len(f.chunks[0])), bad)
			env := assertValidationField(t, rec, "header.X-Chunk-Sha256")
			if env.Error.Details["reason"] != "must be 64 lowercase hex characters" {
				t.Fatalf("bad header %q reason = %q", bad, env.Error.Details["reason"])
			}
		}
	})
	t.Run("duplicate chunk sha headers", func(t *testing.T) {
		req := httptest.NewRequest(http.MethodPut, chunkPath("0"), bytes.NewReader(f.chunks[0]))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Add("X-Chunk-Sha256", f.hashes[0])
		req.Header.Add("X-Chunk-Sha256", f.hashes[0])
		rec := env.do(req)
		assertValidationField(t, rec, "header.X-Chunk-Sha256")
	})
	t.Run("invalid chunk index", func(t *testing.T) {
		for _, bad := range []string{"-1", "abc", "01", "1.0", "+1", "", "1%20"} {
			rec := put(bad, bytes.NewReader([]byte("x")), 1, testSHA256Hex([]byte("x")))
			if bad == "" {
				// "/chunks/" produces a trailing empty segment -> route not found.
				assertAPIError(t, rec, http.StatusNotFound, "not_found")
				continue
			}
			assertValidationField(t, rec, "path.chunkIndex")
		}
	})
	t.Run("chunk index beyond max", func(t *testing.T) {
		rec := put("597", bytes.NewReader([]byte("x")), 1, testSHA256Hex([]byte("x")))
		assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
		rec = put("999999", bytes.NewReader([]byte("x")), 1, testSHA256Hex([]byte("x")))
		assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
	})
	t.Run("missing session id / invalid uuid", func(t *testing.T) {
		rec := env.do(env.jsonRequest(http.MethodGet, "/v1/host/uploads/not-a-uuid", token, "", nil))
		assertValidationField(t, rec, "path.uploadSessionId")

		req := httptest.NewRequest(http.MethodPut, "/v1/host/uploads/../chunks/0", bytes.NewReader([]byte("x")))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("X-Chunk-Sha256", testSHA256Hex([]byte("x")))
		rec = env.do(req)
		assertValidationField(t, rec, "path.uploadSessionId")

		req = httptest.NewRequest(http.MethodPut, "/v1/host/uploads/..%2F../chunks/0", bytes.NewReader([]byte("x")))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("X-Chunk-Sha256", testSHA256Hex([]byte("x")))
		rec = env.do(req)
		assertAPIError(t, rec, http.StatusNotFound, "not_found")
	})
	t.Run("digest mismatch", func(t *testing.T) {
		rec := put("0", bytes.NewReader(f.chunks[0]), int64(len(f.chunks[0])), f.hashes[1])
		assertAPIError(t, rec, http.StatusConflict, "conflict")
	})
	t.Run("empty body", func(t *testing.T) {
		rec := put("0", bytes.NewReader(nil), 0, testSHA256Hex(nil))
		assertAPIError(t, rec, http.StatusBadRequest, "validation_error")
	})
	t.Run("declared content length over chunk size", func(t *testing.T) {
		reader := &failOnReadReader{}
		rec := put("0", reader, testChunkSize+1, f.hashes[0])
		assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
		if reader.read {
			t.Fatal("body must not be read when Content-Length already exceeds chunkSize")
		}
	})
	t.Run("streamed body over chunk size is bounded and rejected", func(t *testing.T) {
		reader := &countingReader{remaining: 4 * testChunkSize}
		rec := put("0", reader, -1, f.hashes[0])
		assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
		if reader.read <= testChunkSize {
			t.Fatalf("reader exposed only %d bytes, expected over chunkSize read", reader.read)
		}
		if reader.read > testChunkSize+64*1024 {
			t.Fatalf("handler buffered too much: read %d bytes for chunkSize %d", reader.read, testChunkSize)
		}
		if reader.maxRequested > 64*1024 {
			t.Fatalf("single Read requested %d bytes; chunk body must stream with a small buffer", reader.maxRequested)
		}
		env.assertNoLeak(rec, token)
	})
	t.Run("final chunk larger than remaining total", func(t *testing.T) {
		over := make([]byte, 4097)
		rec := put("1", bytes.NewReader(over), int64(len(over)), testSHA256Hex(over))
		assertAPIError(t, rec, http.StatusRequestEntityTooLarge, "payload_too_large")
	})
	t.Run("final chunk shorter than remaining total", func(t *testing.T) {
		short := f.chunks[1][:100]
		rec := put("1", bytes.NewReader(short), int64(len(short)), testSHA256Hex(short))
		assertAPIError(t, rec, http.StatusBadRequest, "validation_error")
	})
	t.Run("duplicate chunk with different hash conflicts even with valid body hash", func(t *testing.T) {
		// First upload chunk 0 successfully.
		rec := put("0", bytes.NewReader(f.chunks[0]), int64(len(f.chunks[0])), f.hashes[0])
		if rec.Code != http.StatusOK {
			t.Fatalf("chunk 0 status = %d; body=%s", rec.Code, rec.Body.String())
		}
		other := append([]byte(nil), f.chunks[0]...)
		other[0] ^= 0xff
		rec = put("0", bytes.NewReader(other), int64(len(other)), testSHA256Hex(other))
		assertAPIError(t, rec, http.StatusConflict, "conflict")
	})
}

func TestRoutingMethodAndProtocolErrors(t *testing.T) {
	env := newTestEnv(t, nil)
	token := env.token(nil)
	missing := newTestUUID(t)

	t.Run("unknown routes are JSON 404", func(t *testing.T) {
		for _, path := range []string{"/", "/healthz", "/readyz", "/v1/host/uploads/", "/v1/host/uploads//x", "/v1/host/uploads/" + missing + "/chunks", "/v1/host/nope"} {
			rec := env.do(httptest.NewRequest(http.MethodGet, path, nil))
			assertAPIError(t, rec, http.StatusNotFound, "not_found")
		}
	})
	t.Run("method not allowed with Allow header", func(t *testing.T) {
		cases := []struct {
			method string
			path   string
			allow  string
		}{
			{http.MethodGet, "/v1/host/uploads", "POST"},
			{http.MethodPatch, "/v1/host/uploads", "POST"},
			{http.MethodPost, "/v1/host/uploads/" + missing, "GET, DELETE"},
			{http.MethodGet, "/v1/host/uploads/" + missing + "/chunks/0", "PUT"},
			{http.MethodGet, "/v1/host/uploads/" + missing + "/complete", "POST"},
			{http.MethodPut, "/v1/host/attachments/" + missing, "GET, DELETE"},
			{http.MethodHead, "/v1/host/attachments/" + missing, "GET, DELETE"},
		}
		for _, tc := range cases {
			rec := env.do(httptest.NewRequest(tc.method, tc.path, nil))
			assertAPIError(t, rec, http.StatusMethodNotAllowed, "method_not_allowed")
			if got := rec.Header().Get("Allow"); got != tc.allow {
				t.Fatalf("%s %s Allow = %q, want %q", tc.method, tc.path, got, tc.allow)
			}
		}
	})
	t.Run("protocol version header", func(t *testing.T) {
		req := env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missing, token, "", nil)
		req.Header.Set("X-Protocol-Version", "1")
		rec := env.do(req)
		assertAPIError(t, rec, http.StatusNotFound, "not_found")

		for _, value := range []string{"2", "0", "abc", "1.0"} {
			req = env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missing, token, "", nil)
			req.Header.Set("X-Protocol-Version", value)
			rec = env.do(req)
			assertAPIError(t, rec, http.StatusUpgradeRequired, "unsupported_version")
		}
		req = env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missing, token, "", nil)
		req.Header.Add("X-Protocol-Version", "1")
		req.Header.Add("X-Protocol-Version", "1")
		rec = env.do(req)
		assertAPIError(t, rec, http.StatusUpgradeRequired, "unsupported_version")
	})
	t.Run("request id echo and sanitization", func(t *testing.T) {
		requestID := newTestUUID(t)
		req := env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missing, token, "", nil)
		req.Header.Set("X-Request-Id", requestID)
		rec := env.do(req)
		envErr := assertAPIError(t, rec, http.StatusNotFound, "not_found")
		if envErr.Error.RequestID != requestID || rec.Header().Get("X-Request-Id") != requestID {
			t.Fatalf("request id not echoed: body=%q header=%q want=%q", envErr.Error.RequestID, rec.Header().Get("X-Request-Id"), requestID)
		}

		malicious := strings.Repeat("A", 4096)
		req = env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missing, token, "", nil)
		req.Header["X-Request-Id"] = []string{malicious}
		rec = env.do(req)
		envErr = assertAPIError(t, rec, http.StatusNotFound, "not_found")
		if rec.Header().Get("X-Request-Id") == malicious || envErr.Error.RequestID == malicious {
			t.Fatal("invalid X-Request-Id was reflected")
		}
		if !filetransfer.IsUUIDv7(rec.Header().Get("X-Request-Id")) {
			t.Fatalf("generated X-Request-Id = %q", rec.Header().Get("X-Request-Id"))
		}
		env.assertNoLeak(rec, malicious)

		// Duplicate request ids are not trusted.
		req = env.jsonRequest(http.MethodGet, "/v1/host/uploads/"+missing, token, "", nil)
		req.Header["X-Request-Id"] = []string{newTestUUID(t), newTestUUID(t)}
		rec = env.do(req)
		envErr = assertAPIError(t, rec, http.StatusNotFound, "not_found")
		if len(envErr.Error.RequestID) != 36 {
			t.Fatalf("request id = %q", envErr.Error.RequestID)
		}
	})
}
