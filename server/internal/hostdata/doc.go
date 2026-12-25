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
//   - Attachment authorization uses Config.AttachmentPolicy. The built-in
//     DownloadTokenPolicy verifies Worker-issued HMAC-SHA256 attachment tokens
//     locally against the shared upload-token secret. Download tokens
//     (`zfvoice-download-v1`, embedded in Attachment.downloadUrl as
//     `download_token` by control-plane/worker/src/routes/uploads.js)
//     authorize a single GET download bound to the attachment, server, channel,
//     uploader and requesting user; delete tokens (`zfvoice-delete-v1`,
//     returned only to the uploader or a server owner/admin in the
//     `X-Attachment-Delete-Token` header of the metadata read) authorize only
//     DELETE of the bound attachment. Host.Run installs the built-in policy by
//     default when no custom policy is supplied. Download tokens arrive either
//     as the download_token query parameter or as Authorization: Bearer
//     <token>; supplying both is rejected with 400 bad_request, and the query
//     parameter is rejected on non-download operations. Delete tokens must be
//     sent as Authorization: Bearer. Expired tokens return 401 expired,
//     wrong-secret tokens 401 unauthorized, and foreign-server/attachment or
//     wrong-token-type requests (including a download token on DELETE) 403
//     forbidden. A nil policy also fails closed with 403.
//   - Create/complete idempotency uses a bounded, TTL cache keyed by
//     sha256(scope, serverId, token jti, resource, Idempotency-Key). When
//     Config.IdempotencyDir is set (host.Run passes <data root>/idempotency)
//     completed responses are persisted there as 0600 JSON records written
//     atomically through a synced temp file and rename, then reloaded on the
//     next start, so an identical retry replays the stored response
//     (Idempotency-Replayed: true) across a host restart while a different
//     body still conflicts. Records store only the key hash, request-body
//     hash, status, body and expiry (never the raw key, Idempotency-Key or
//     upload token). Expired or key-hash-mismatched records are removed on
//     open; corrupt, oversized or unknown files are ignored without failing
//     startup, and a failed write degrades to process-local replay. The store
//     is single-host: it is not shared between hosts, and a replayed create
//     may reference a session that has since expired or been aborted.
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
