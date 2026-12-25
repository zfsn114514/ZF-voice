// Attachment metadata + upload authorization routes
// (contract docs/contracts/paths/uploads.yaml, API §2.6).
//
//   POST /v1/channels/:channelId/attachments/upload-authorization
//        authenticated + Idempotency-Key -> 201 UploadAuthorization
//   GET  /v1/attachments/:attachmentId
//        authenticated -> 200 Attachment metadata (never `storageKey`)
//
// Scope boundary:
//   - `/v1/host/*` endpoints belong to the owner's Go host data plane (5 GB
//     chunk uploads, Range downloads). They are intentionally NOT registered
//     here, so the Worker answers 404 for those paths.
//   - The upload token is a stateless HMAC-SHA256 token:
//         base64url(JSON payload) . base64url(HMAC-SHA256(secret, payloadPart))
//     where `payloadPart` is the ASCII base64url segment (JWT-style signing
//     input). Payload fields: typ, serverId, channelId, userId, maxBytes,
//     chunkSize, iat, exp, jti. TTL is 900 seconds (15 minutes).
//     Signing secret is read from `env.UPLOAD_TOKEN_SECRET`; when missing the
//     route fails closed with `503 service_unavailable`. Token verification and
//     single-purpose consumption are enforced by the Go host (not implemented
//     in this repository yet).
//   - `uploadUrl` targets the owner host derived from the server row:
//     `servers.public_endpoint` (documented as https://...) is preferred;
//     `servers.livekit_url` (wss://...) is used only as a fallback host source
//     with the scheme upgraded to https://. Both are host-only origins and the
//     path is always `/v1/host/uploads`. When neither is configured the route
//     returns `503 service_unavailable` instead of guessing a host.
//   - `Attachment.downloadUrl` points at the host download endpoint
//     `/v1/host/attachments/:attachmentId` on the same host origin; it is
//     omitted (optional field) when the server has no host endpoint configured.
//     When a host endpoint exists the URL carries a short-lived host-verifiable
//     download token in the `download_token` query parameter:
//         base64url(JSON payload) . base64url(HMAC-SHA256(secret, payloadPart))
//     with `secret = env.UPLOAD_TOKEN_SECRET`. Payload fields: typ, attachmentId,
//     serverId, channelId, uploaderId, userId, iat, exp, jti (TTL 300 seconds).
//     The Go host data plane verifies it locally, binds it to the attachment
//     and server, and authorizes a single download; it never grants delete.
//     `userId` is the requesting account re-authorized by this route on every
//     metadata read, so membership/ban/visibility changes take effect on the
//     next metadata request (within the token TTL). When the signing secret is
//     missing this route fails closed with 503 instead of returning an
//     unusable URL.
//   - `DELETE /v1/host/attachments/:attachmentId` (contract permission
//     "uploader-or-admin") is authorized with a separate short-lived delete
//     token issued in the `X-Attachment-Delete-Token` response header of
//     `GET /v1/attachments/:attachmentId`. It is only returned when the
//     requester is the attachment uploader or an owner/admin of the server
//     (`membership.role` is `owner` or `admin`), and only when a host endpoint
//     exists. Payload: typ `zfvoice-delete-v1`, attachmentId, serverId,
//     channelId, uploaderId, userId, iat, exp, jti (TTL 300 seconds), signed
//     with `UPLOAD_TOKEN_SECRET` in the same format as the download token.
//     The host accepts delete tokens only for DELETE of the bound attachment
//     and rejects download tokens for DELETE. Keeping the delete token out of
//     `downloadUrl` ensures a shared download link never carries delete rights.
//   - Per-server upload quota: `servers.max_upload_bytes_per_user` compared
//     against the sum of the user's non-deleted `attachment_metadata.size_bytes`
//     on that server plus the requested `sizeBytes`; violations return
//     `413 quota_exceeded`.

import { ApiError } from '../http/errors.js';
import {
  LIMITS,
  SHA256_HEX_RE,
  assertInteger,
  assertKnownKeys,
  assertString,
  assertUuid7,
  readJsonBodyWithRaw,
  requireIdempotencyKey,
} from '../http/validate.js';
import { resolveSession } from '../auth/sessions.js';
import { base64UrlEncode, uuidv7 } from '../auth/tokens.js';
import { addSecondsIso, first, nowIso } from '../db/d1.js';
import { runIdempotent } from '../middleware/idempotency.js';
import { writeAuditLog } from '../audit.js';
import { requireChannelAccess } from './messages.js';

const UPLOAD_AUTHORIZATION_KEYS = ['filename', 'mimeType', 'sizeBytes', 'sha256Hex'];
const UPLOAD_TOKEN_TYPE = 'zfvoice-upload-v1';
const UPLOAD_AUTH_TTL_SECONDS = 900;
const DOWNLOAD_TOKEN_TYPE = 'zfvoice-download-v1';
const DELETE_TOKEN_TYPE = 'zfvoice-delete-v1';
const DOWNLOAD_TOKEN_TTL_SECONDS = 300;
const ATTACHMENT_DELETE_TOKEN_HEADER = 'X-Attachment-Delete-Token';
const MAX_BYTES = LIMITS.maxAttachmentBytes; // 5,000,000,000
const CHUNK_SIZE = LIMITS.defaultChunkBytes; // 8,388,608 (8 MiB)
const MIME_TYPE_RE = /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/;

// ---------------------------------------------------------------------------
// Host URL + token helpers
// ---------------------------------------------------------------------------

/**
 * Derives `https://<host>` from the server's public endpoint (preferred) or
 * the LiveKit signaling URL (fallback host only). Returns null when neither
 * is configured.
 */
function resolveHostBase(server) {
  for (const candidate of [server.public_endpoint, server.livekit_url]) {
    if (typeof candidate !== 'string' || candidate.trim() === '') continue;
    try {
      const parsed = new URL(candidate.trim());
      if (parsed.host) return `https://${parsed.host}`;
    } catch {
      // ignore malformed candidate, try the next one
    }
  }
  return null;
}

function buildHostUrl(server, pathname) {
  const base = resolveHostBase(server);
  return base === null ? null : `${base}${pathname}`;
}

async function hmacSha256Base64Url(secret, message) {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    'raw',
    encoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign('HMAC', key, encoder.encode(message));
  return base64UrlEncode(new Uint8Array(signature));
}

async function issueUploadToken(secret, claims) {
  const payload = {
    typ: UPLOAD_TOKEN_TYPE,
    serverId: claims.serverId,
    channelId: claims.channelId,
    userId: claims.userId,
    maxBytes: MAX_BYTES,
    chunkSize: CHUNK_SIZE,
    iat: claims.iat,
    exp: claims.exp,
    jti: claims.jti,
  };
  const payloadPart = base64UrlEncode(new TextEncoder().encode(JSON.stringify(payload)));
  const signaturePart = await hmacSha256Base64Url(secret, payloadPart);
  return `${payloadPart}.${signaturePart}`;
}

/**
 * Issues a short-lived, attachment-bound token (download or delete) verifiable
 * by the owner Go host with the shared `UPLOAD_TOKEN_SECRET` (see file header).
 */
async function issueAttachmentToken(secret, typ, claims) {
  const payload = {
    typ,
    attachmentId: claims.attachmentId,
    serverId: claims.serverId,
    channelId: claims.channelId,
    uploaderId: claims.uploaderId,
    userId: claims.userId,
    iat: claims.iat,
    exp: claims.exp,
    jti: claims.jti,
  };
  const payloadPart = base64UrlEncode(new TextEncoder().encode(JSON.stringify(payload)));
  const signaturePart = await hmacSha256Base64Url(secret, payloadPart);
  return `${payloadPart}.${signaturePart}`;
}

function validateUploadAuthorizationBody(body) {
  assertKnownKeys(body, 'body', UPLOAD_AUTHORIZATION_KEYS);
  for (const field of UPLOAD_AUTHORIZATION_KEYS) {
    if (!Object.prototype.hasOwnProperty.call(body, field)) {
      throw ApiError.validation(`body.${field}`, 'is required');
    }
  }
  const filename = assertString(body.filename, 'body.filename', { min: 1, max: 255 });
  const mimeType = assertString(body.mimeType, 'body.mimeType', {
    min: 1,
    max: 255,
    pattern: MIME_TYPE_RE,
  });
  const sizeBytes = assertInteger(body.sizeBytes, 'body.sizeBytes', { min: 0, max: MAX_BYTES });
  const sha256Hex = assertString(body.sha256Hex, 'body.sha256Hex', {
    min: 64,
    max: 64,
    pattern: SHA256_HEX_RE,
  });
  return { filename, mimeType, sizeBytes, sha256Hex };
}

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

async function authorizeUpload(ctx) {
  const session = await resolveSession(ctx);
  ctx.rateLimit('uploads.authorize', { limit: 60, windowSeconds: 60, key: session.accountId });
  const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
  requireIdempotencyKey(ctx.request);

  const secret = ctx.env?.UPLOAD_TOKEN_SECRET;
  if (typeof secret !== 'string' || secret.length === 0) {
    throw new ApiError('service_unavailable', 'Upload authorization signing is not configured');
  }

  const { value: body, raw } = await readJsonBodyWithRaw(ctx.request);
  const input = validateUploadAuthorizationBody(body);
  const { channel, server, membership } = await requireChannelAccess(ctx, channelId, session);

  const uploadUrl = buildHostUrl(server, '/v1/host/uploads');
  if (uploadUrl === null) {
    throw new ApiError('service_unavailable', 'Server host endpoint is not configured');
  }

  return runIdempotent(ctx, {
    scope: 'uploads.authorize',
    accountId: session.accountId,
    requestBody: raw,
    handler: async () => {
      const usedRow = await first(
        ctx.db,
        `SELECT COALESCE(SUM(size_bytes), 0) AS used_bytes
           FROM attachment_metadata
          WHERE server_id = ? AND uploader_account_id = ? AND status != 'deleted'`,
        server.id,
        session.accountId,
      );
      const usedBytes = Number(usedRow?.used_bytes ?? 0);
      const limitBytes = Number(server.max_upload_bytes_per_user ?? MAX_BYTES);
      if (
        limitBytes <= 0 ||
        input.sizeBytes > limitBytes ||
        usedBytes + input.sizeBytes > limitBytes
      ) {
        throw new ApiError('quota_exceeded', 'Server upload quota exceeded', {
          details: { limitBytes, usedBytes, requestedBytes: input.sizeBytes },
        });
      }

      const now = ctx.now();
      const iat = Math.floor(now.getTime() / 1000);
      const exp = iat + UPLOAD_AUTH_TTL_SECONDS;
      const expiresAt = addSecondsIso(now, UPLOAD_AUTH_TTL_SECONDS);
      const jti = uuidv7(now.getTime());
      const uploadToken = await issueUploadToken(secret, {
        serverId: server.id,
        channelId: channel.id,
        userId: session.accountId,
        iat,
        exp,
        jti,
      });

      // Audit details are redacted: the upload token is never logged or stored.
      await writeAuditLog(ctx, {
        actorAccountId: session.accountId,
        actor: { accountId: session.accountId, role: membership.role, type: 'account' },
        action: 'upload.authorization.issue',
        targetType: 'upload_session',
        targetId: jti,
        serverId: server.id,
        channelId: channel.id,
        result: 'success',
        details: {
          filename: input.filename,
          mimeType: input.mimeType,
          sizeBytes: input.sizeBytes,
          maxBytes: MAX_BYTES,
          chunkSize: CHUNK_SIZE,
          expiresAt,
        },
      });

      return {
        status: 201,
        body: {
          uploadToken,
          uploadUrl,
          serverId: server.id,
          channelId: channel.id,
          userId: session.accountId,
          maxBytes: MAX_BYTES,
          chunkSize: CHUNK_SIZE,
          expiresAt,
        },
      };
    },
  });
}

async function getAttachmentMetadata(ctx) {
  const session = await resolveSession(ctx);
  ctx.rateLimit('attachments.get', { limit: 300, windowSeconds: 60, key: session.accountId });
  const attachmentId = assertUuid7(ctx.params.attachmentId, 'path.attachmentId');

  const secret = ctx.env?.UPLOAD_TOKEN_SECRET;
  if (typeof secret !== 'string' || secret.length === 0) {
    throw new ApiError('service_unavailable', 'Attachment download signing is not configured');
  }

  // `storage_key` is deliberately never selected: internal storage keys must
  // never reach clients.
  const row = await first(
    ctx.db,
    `SELECT id, server_id, channel_id, uploader_account_id, file_name, mime_type,
            size_bytes, sha256, status, created_at, deleted_at
       FROM attachment_metadata
      WHERE id = ?`,
    attachmentId,
  );
  if (!row || row.status === 'deleted') {
    throw ApiError.notFound('Attachment not found');
  }

  const { server, membership } = await requireChannelAccess(ctx, row.channel_id, session);
  const downloadUrl = buildHostUrl(server, `/v1/host/attachments/${row.id}`);

  const attachment = {
    attachmentId: row.id,
    serverId: row.server_id,
    channelId: row.channel_id,
    uploaderId: row.uploader_account_id,
    filename: row.file_name,
    mimeType: row.mime_type,
    sizeBytes: row.size_bytes,
    sha256Hex: row.sha256,
    createdAt: row.created_at,
    deletedAt: row.deleted_at ?? null,
  };
  if (downloadUrl !== null) {
    const now = ctx.now();
    const iat = Math.floor(now.getTime() / 1000);
    const tokenClaims = {
      attachmentId: row.id,
      serverId: row.server_id,
      channelId: row.channel_id,
      uploaderId: row.uploader_account_id,
      userId: session.accountId,
      iat,
      exp: iat + DOWNLOAD_TOKEN_TTL_SECONDS,
      jti: uuidv7(now.getTime()),
    };
    const downloadToken = await issueAttachmentToken(secret, DOWNLOAD_TOKEN_TYPE, tokenClaims);
    attachment.downloadUrl = `${downloadUrl}?download_token=${downloadToken}`;

    const canDelete =
      row.uploader_account_id === session.accountId ||
      membership.role === 'owner' ||
      membership.role === 'admin';
    if (canDelete) {
      const deleteToken = await issueAttachmentToken(secret, DELETE_TOKEN_TYPE, {
        ...tokenClaims,
        jti: uuidv7(now.getTime()),
      });
      return ctx.json(attachment, {
        headers: { [ATTACHMENT_DELETE_TOKEN_HEADER]: deleteToken },
      });
    }
  }
  return ctx.json(attachment);
}

export function registerUploadRoutes(router, deps) {
  void deps;
  router.post('/v1/channels/:channelId/attachments/upload-authorization', authorizeUpload);
  router.get('/v1/attachments/:attachmentId', getAttachmentMetadata);
}
