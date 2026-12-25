// Package hostdata wires the filetransfer host engine into the HTTP data
// plane described by docs/contracts/paths/uploads.yaml and API_CONTRACT.md
// §2.6. It only implements http.Handler values; it never opens a listener.
//
// Routes (all responses carry X-Protocol-Version: 1, X-Request-Id,
// Cache-Control: no-store and X-RateLimit-Limit/Remaining/Reset; errors always
// use the canonical JSON error envelope from docs/contracts/schemas/error.json):
//
//	POST   /v1/host/uploads                                  create upload session
//	GET    /v1/host/uploads/{uploadSessionId}                query resumable session
//	PUT    /v1/host/uploads/{uploadSessionId}/chunks/{index} stream one chunk
//	POST   /v1/host/uploads/{uploadSessionId}/complete       verify and commit
//	DELETE /v1/host/uploads/{uploadSessionId}                abort session
//	GET    /v1/host/attachments/{attachmentId}               streaming download
//	DELETE /v1/host/attachments/{attachmentId}               delete attachment
//
// Upload endpoints authenticate with the Worker-issued HMAC-SHA256
// "UploadBearer" token (see control-plane/worker/src/routes/uploads.js):
//
//	base64url(JSON payload) "." base64url(HMAC-SHA256(secret, payloadPart))
//
// where payloadPart is the ASCII bytes of the first base64url segment. The
// signature is compared in constant time; typ, issuer TTL, exp, iat, serverId,
// maxBytes and chunkSize are all validated against Config. If
// Config.UploadTokenSecret is empty every upload endpoint fails closed with
// 503 service_unavailable. Tokens are never logged.
//
// Known gaps / deployment requirements:
//
//   - Attachment download/delete authorization is delegated to
//     Config.AttachmentPolicy because the frozen contract does not define a
//     verifiable download-token format (session tokens are stored hashed in
//     the Worker's D1 database and cannot be verified locally by the host).
//     A nil AttachmentPolicy fails closed: GET/DELETE attachments return 403
//     forbidden. Production wiring must inject a policy backed by the Worker
//     (for example a host-verifiable download token or an authenticated
//     channel-membership lookup); the policy also receives the raw
//     Authorization header for "authenticated-or-download-token" handling.
//   - Create/complete idempotency is an in-memory, bounded, TTL cache. It is
//     lost on restart; after a restart a retried Idempotency-Key creates a new
//     upload session (the engine itself still makes Complete idempotent for
//     identical parameters).
//   - Upload/download bandwidth limits are enforced in this handler through
//     Config.UploadBytesPerSecond / Config.DownloadBytesPerSecond: one shared
//     token bucket per direction paces chunk PUT bodies and attachment GET
//     bodies with backpressure (zero disables shaping).
//   - Request-rate limits are enforced per direction and per dimension
//     (server, channel, user) through the six Config.*RequestsPerMinute
//     fields in internal/ratelimit (fixed one-minute windows, bounded
//     in-memory buckets). Every response carries X-RateLimit-Limit/Remaining/
//     Reset; responses that never reach a bucket (auth failures, unsupported
//     protocol version, unknown routes, 405) report the 0/0/0 sentinel and do
//     not consume quota. An exceeded bucket returns 429 rate_limited with an
//     integer Retry-After (>= 1) before the request body is read or any
//     session/idempotency/engine state is touched. A zero dimension is
//     disabled. Counters are process-local and reset on restart.
//   - Multipart/byteranges and HEAD downloads are intentionally not supported
//     (HEAD receives 405 with Allow), matching filetransfer and the contract.
package hostdata
