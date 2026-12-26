// Server domain routes (contract §2.3 / §2.4): discovery, server creation,
// one-time host enrollment, heartbeat, host-token rotation, member listing /
// role management and persistent server-scoped moderation (bans / mutes).
//
// Security rules enforced here:
//   - Roles are always resolved from server_memberships for the path serverId;
//     client supplied roles/serverIds are rejected as unknown fields.
//   - Host tokens are matched by hash and bound to the path serverId.
//   - Enrollment tokens are consumed with a single atomic guarded UPDATE.
//   - Public responses never include secret_hash / token_hash / private metrics.
//   - All timestamps written to D1 use fixed 3-digit fractional seconds.

import { ApiError } from '../http/errors.js';
import {
  assertArray,
  assertBoolean,
  assertEnum,
  assertInteger,
  assertKnownKeys,
  assertPlainObject,
  assertRfc3339Utc,
  assertString,
  assertUuid7,
  isUuid7,
  parsePagination,
  readJsonBody,
  readJsonBodyWithRaw,
  requireIdempotencyKey,
} from '../http/validate.js';
import {
  addSecondsIso,
  all,
  decodeCursor,
  encodeCursor,
  first,
  isUniqueConstraintError,
  nowIso,
  paginate,
  run,
} from '../db/d1.js';
import {
  issueEnrollmentToken,
  issueHostToken,
  loadMembership,
  requireEnrollmentToken,
  requireHostToken,
  requireServerMember,
  resolveSession,
} from '../auth/sessions.js';
import { randomToken, sha256Hex, uuidv7 } from '../auth/tokens.js';
import { liveKitRoomName } from '../auth/livekit.js';
import { runIdempotent } from '../middleware/idempotency.js';
import { writeAuditLog } from '../audit.js';
import { createLiveKitAdmin, REVOCATION_STATUS } from '../livekit_admin.js';

export const HEARTBEAT_INTERVAL_SECONDS = 30;
export const HEARTBEAT_TTL_SECONDS = 90;
export const ENROLLMENT_TTL_SECONDS = 900;
export const HOST_TOKEN_TTL_SECONDS = 3600;

// Contract Server.livekitUrl requires a wss:// string even before the host has
// enrolled; `.invalid` is a reserved TLD placeholder overwritten at enrollment.
const PLACEHOLDER_LIVEKIT_URL = 'wss://unconfigured.invalid';
const WSS_URL_RE = /^wss:\/\/[^\s]+$/;
const STUN_URL_RE = /^stuns?:/;

// A permanent mute has no dedicated status column; muted_until_at NULL means
// "not muted", so an indefinite mute uses a far-future RFC3339 sentinel.
const INDEFINITE_UNTIL = '9999-12-31T23:59:59.999Z';

const SERVER_COLUMNS = `
  s.id,
  s.owner_account_id,
  s.name,
  s.description,
  s.region,
  s.status,
  s.discovery_visible,
  s.livekit_url,
  s.ice_servers_json,
  s.online_user_count,
  s.max_concurrent_users,
  s.max_channels,
  s.max_live_streams,
  s.max_upload_bytes_per_user,
  s.max_download_bytes_per_user,
  s.created_at,
  s.updated_at,
  h.status AS hb_status,
  h.expires_at AS hb_expires_at,
  h.last_heartbeat_at AS hb_last_heartbeat_at`;

function isCheckConstraintError(error) {
  return /CHECK constraint failed|SQLITE_CONSTRAINT_CHECK/i.test(String(error?.message ?? error ?? ''));
}

function applyRateLimit(ctx, bucket, limit, key) {
  ctx.rateLimit(bucket, { limit, windowSeconds: 60, ...(key ? { key } : {}) });
}

function parseIceServers(raw) {
  if (typeof raw !== 'string') return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

function normalizeRfc3339Utc(value, field) {
  assertRfc3339Utc(value, field);
  const ms = Date.parse(value);
  if (!Number.isFinite(ms)) throw ApiError.validation(field, 'must be a valid UTC timestamp');
  const iso = new Date(ms).toISOString();
  // Reject calendar rollover such as 2026-02-30 that Date.parse silently accepts.
  if (iso.slice(0, 19) !== value.slice(0, 19)) {
    throw ApiError.validation(field, 'must be a valid UTC timestamp');
  }
  return iso;
}

async function loadServerWithHeartbeat(ctx, serverId) {
  return first(
    ctx.db,
    `SELECT ${SERVER_COLUMNS}
       FROM servers s
       LEFT JOIN server_heartbeats h ON h.server_id = s.id
      WHERE s.id = ?`,
    serverId,
  );
}

/** Maps a server row (+ heartbeat join) to the contract Server JSON object. */
function renderServer(row, nowText) {
  const online =
    row.status === 'active' &&
    row.hb_status === 'online' &&
    typeof row.hb_expires_at === 'string' &&
    row.hb_expires_at > nowText;
  return {
    serverId: row.id,
    ownerId: row.owner_account_id,
    name: row.name,
    description: row.description ?? '',
    region: row.region ?? null,
    status: online ? 'online' : 'offline',
    discoveryVisible: Boolean(row.discovery_visible),
    livekitUrl: row.livekit_url ?? PLACEHOLDER_LIVEKIT_URL,
    iceServers: parseIceServers(row.ice_servers_json),
    onlineUserCount: row.online_user_count ?? 0,
    limits: {
      maxConcurrentUsers: row.max_concurrent_users,
      maxChannels: row.max_channels,
      maxLivestreams: row.max_live_streams,
      // DB columns are NOT NULL (0..5e9); 0 is the stored representation of null.
      maxUploadBytesPerUser: row.max_upload_bytes_per_user === 0 ? null : row.max_upload_bytes_per_user,
      maxDownloadBytesPerUser: row.max_download_bytes_per_user === 0 ? null : row.max_download_bytes_per_user,
    },
    lastHeartbeatAt: row.hb_last_heartbeat_at ?? null,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

function renderMember(row) {
  return {
    serverId: row.server_id,
    userId: row.account_id,
    role: row.role,
    nickname: row.nickname ?? null,
    joinedAt: row.created_at,
    mutedUntil: row.muted_until_at ?? null,
    bannedUntil: row.banned_until_at ?? null,
  };
}

function validateWssUrl(value, field) {
  if (typeof value !== 'string' || value.length < 7 || value.length > 512 || !WSS_URL_RE.test(value)) {
    throw ApiError.validation(field, 'must be a wss:// URL without whitespace');
  }
  return value;
}

function validateIceServers(value, field) {
  assertArray(value, field, { min: 0, max: 20 });
  return value.map((item, index) => {
    const itemField = `${field}[${index}]`;
    assertPlainObject(item, itemField);
    assertKnownKeys(item, itemField, ['urls', 'username', 'credential']);
    if (!('urls' in item)) throw ApiError.validation(`${itemField}.urls`, 'is required');
    assertArray(item.urls, `${itemField}.urls`, { min: 1, max: 10 });
    const urls = item.urls.map((url, urlIndex) => {
      const urlField = `${itemField}.urls[${urlIndex}]`;
      if (typeof url !== 'string') throw ApiError.validation(urlField, 'must be a string');
      if (url.length < 5 || url.length > 512 || /\s/.test(url)) {
        throw ApiError.validation(urlField, 'has an invalid format');
      }
      if (/turn:/i.test(url) || !STUN_URL_RE.test(url)) {
        throw ApiError.validation(urlField, 'must be a STUN URL (stun: or stuns:); TURN is not supported in v1');
      }
      return url;
    });
    const server = { urls };
    if ('username' in item) {
      server.username = assertString(item.username, `${itemField}.username`, { min: 0, max: 256 });
    }
    if ('credential' in item) {
      server.credential = assertString(item.credential, `${itemField}.credential`, { min: 0, max: 512 });
    }
    return server;
  });
}

function validateCreateServerBody(value) {
  assertKnownKeys(value, 'body', ['name', 'description', 'region']);
  if (!('name' in value)) throw ApiError.validation('body.name', 'is required');
  const name = assertString(value.name, 'body.name', { min: 1, max: 64 });
  // D1 CHECK requires servers.name length BETWEEN 2 AND 64; surface a clean
  // validation error instead of a 500 for the 1-character boundary.
  if (name.length < 2) throw ApiError.validation('body.name', 'must be at least 2 characters');
  let description = '';
  if ('description' in value) {
    description = assertString(value.description, 'body.description', { min: 0, max: 500 });
  }
  let region = null;
  if ('region' in value && value.region !== null) {
    region = assertString(value.region, 'body.region', { min: 0, max: 32 });
  }
  return { name, description, region };
}

function validateHostEnrollBody(value) {
  assertKnownKeys(value, 'body', ['livekitUrl', 'publicHost']);
  if (!('livekitUrl' in value)) throw ApiError.validation('body.livekitUrl', 'is required');
  const livekitUrl = validateWssUrl(value.livekitUrl, 'body.livekitUrl');
  let publicHost = null;
  if ('publicHost' in value && value.publicHost !== null) {
    publicHost = assertString(value.publicHost, 'body.publicHost', { min: 1, max: 253 });
  }
  return { livekitUrl, publicHost };
}

function validateUpdateServerBody(value) {
  assertKnownKeys(value, 'body', ['name', 'description', 'region', 'discoveryVisible', 'limits', 'livekitUrl', 'iceServers']);
  const updates = {};
  const fields = [];

  if ('name' in value) {
    const name = assertString(value.name, 'body.name', { min: 1, max: 64 });
    if (name.length < 2) throw ApiError.validation('body.name', 'must be at least 2 characters');
    updates.name = name;
    fields.push('name');
  }
  if ('description' in value) {
    updates.description = assertString(value.description, 'body.description', { min: 0, max: 500 });
    fields.push('description');
  }
  if ('region' in value) {
    updates.region = value.region === null ? null : assertString(value.region, 'body.region', { min: 0, max: 32 });
    fields.push('region');
  }
  if ('discoveryVisible' in value) {
    updates.discovery_visible = assertBoolean(value.discoveryVisible, 'body.discoveryVisible') ? 1 : 0;
    fields.push('discoveryVisible');
  }
  if ('livekitUrl' in value) {
    updates.livekit_url = validateWssUrl(value.livekitUrl, 'body.livekitUrl');
    fields.push('livekitUrl');
  }
  if ('iceServers' in value) {
    updates.ice_servers_json = JSON.stringify(validateIceServers(value.iceServers, 'body.iceServers'));
    fields.push('iceServers');
  }
  if ('limits' in value) {
    assertPlainObject(value.limits, 'body.limits');
    const limits = assertKnownKeys(value.limits, 'body.limits', [
      'maxConcurrentUsers',
      'maxChannels',
      'maxLivestreams',
      'maxUploadBytesPerUser',
      'maxDownloadBytesPerUser',
    ]);
    if ('maxConcurrentUsers' in limits) {
      updates.max_concurrent_users = assertInteger(limits.maxConcurrentUsers, 'body.limits.maxConcurrentUsers', { min: 1, max: 100_000 });
    }
    if ('maxChannels' in limits) {
      updates.max_channels = assertInteger(limits.maxChannels, 'body.limits.maxChannels', { min: 1, max: 10_000 });
    }
    if ('maxLivestreams' in limits) {
      updates.max_live_streams = assertInteger(limits.maxLivestreams, 'body.limits.maxLivestreams', { min: 0, max: 1_000 });
    }
    if ('maxUploadBytesPerUser' in limits) {
      updates.max_upload_bytes_per_user =
        limits.maxUploadBytesPerUser === null
          ? 0
          : assertInteger(limits.maxUploadBytesPerUser, 'body.limits.maxUploadBytesPerUser', { min: 1, max: 5_000_000_000 });
    }
    if ('maxDownloadBytesPerUser' in limits) {
      updates.max_download_bytes_per_user =
        limits.maxDownloadBytesPerUser === null
          ? 0
          : assertInteger(limits.maxDownloadBytesPerUser, 'body.limits.maxDownloadBytesPerUser', { min: 1, max: 5_000_000_000 });
    }
    fields.push('limits');
  }

  return { updates, fields };
}

function validateModerationBody(value, nowText) {
  assertKnownKeys(value, 'body', ['userId', 'reason', 'expiresAt']);
  if (!('userId' in value)) throw ApiError.validation('body.userId', 'is required');
  assertUuid7(value.userId, 'body.userId');
  let reason = null;
  if ('reason' in value && value.reason !== null) {
    reason = assertString(value.reason, 'body.reason', { min: 0, max: 280 });
  }
  let expiresAt = null;
  if ('expiresAt' in value && value.expiresAt !== null) {
    expiresAt = normalizeRfc3339Utc(value.expiresAt, 'body.expiresAt');
    if (expiresAt <= nowText) {
      throw ApiError.validation('body.expiresAt', 'must be in the future');
    }
  }
  return { userId: value.userId, reason, expiresAt };
}

/** Rejects owner targets and admin-on-peer-admin actions. */
function assertModerationTargetAllowed(actorMembership, target) {
  if (target.role === 'owner') {
    throw new ApiError('forbidden', 'The server owner cannot be moderated or removed');
  }
  if (actorMembership.role === 'admin' && target.role === 'admin') {
    throw new ApiError('forbidden', 'Admins cannot act on another admin');
  }
}

async function audit(ctx, { accountId, role, action, targetType, targetId, serverId, details = null }) {
  return writeAuditLog(ctx, {
    actorAccountId: accountId,
    actor: { accountId, role },
    action,
    targetType,
    targetId,
    serverId,
    result: 'success',
    details,
  });
}

export function registerServerRoutes(router, deps) {
  const livekitAdmin = deps?.livekitAdmin ?? createLiveKitAdmin({ fetch: deps?.fetch });

  /**
   * Best-effort media revocation (kick/ban/mute/unmute). Always returns a
   * redacted outcome record; never throws and never changes the control-plane
   * response status or body shape.
   */
  async function revokeMedia(ctx, { serverId, identity, action }) {
    try {
      const server = await first(ctx.db, 'SELECT livekit_url FROM servers WHERE id = ?', serverId);
      const livekitUrl = typeof server?.livekit_url === 'string' ? server.livekit_url : null;
      const channelRows = await all(
        ctx.db,
        "SELECT id FROM channels WHERE server_id = ? AND status = 'active'",
        serverId,
      );
      const rooms = channelRows.map((channel) => liveKitRoomName(serverId, channel.id));
      const args = { env: ctx.env, livekitUrl, rooms, identity };
      const result =
        action === 'mute' || action === 'unmute'
          ? await livekitAdmin.setPublishPermission({ ...args, canPublish: action === 'unmute' })
          : await livekitAdmin.kick(args);
      return result ?? { status: REVOCATION_STATUS.SKIPPED, reason: 'unconfigured' };
    } catch (error) {
      return { status: REVOCATION_STATUS.FAILED, reason: 'unexpected_error' };
    }
  }

  // -------------------------------------------------------------------------
  // Public discovery
  // -------------------------------------------------------------------------

  router.get('/v1/servers', async (ctx) => {
    applyRateLimit(ctx, 'servers.discover', 120);
    const { limit, cursor } = parsePagination(ctx.url);
    const nowText = nowIso(ctx.now());

    let cur = null;
    if (cursor !== null) {
      cur = decodeCursor('servers.discover', cursor);
      if (typeof cur.createdAt !== 'string' || !isUuid7(cur.serverId)) {
        throw new ApiError('bad_request', 'Invalid cursor');
      }
    }

    const base = `SELECT ${SERVER_COLUMNS}
       FROM servers s
       JOIN server_heartbeats h ON h.server_id = s.id
      WHERE s.status = 'active'
        AND s.discovery_visible = 1
        AND h.status = 'online'
        AND h.expires_at IS NOT NULL
        AND h.expires_at > ?`;

    let rows;
    if (cur) {
      rows = await all(
        ctx.db,
        `${base}
           AND (s.created_at < ? OR (s.created_at = ? AND s.id < ?))
         ORDER BY s.created_at DESC, s.id DESC
         LIMIT ?`,
        nowText,
        cur.createdAt,
        cur.createdAt,
        cur.serverId,
        limit + 1,
      );
    } else {
      rows = await all(
        ctx.db,
        `${base}
         ORDER BY s.created_at DESC, s.id DESC
         LIMIT ?`,
        nowText,
        limit + 1,
      );
    }

    const { items, hasMore } = paginate(rows, limit);
    const last = items[items.length - 1];
    const nextCursor =
      hasMore && last ? encodeCursor('servers.discover', { createdAt: last.created_at, serverId: last.id }) : null;
    return ctx.json({
      items: items.map((row) => renderServer(row, nowText)),
      nextCursor,
      hasMore,
    });
  });

  // -------------------------------------------------------------------------
  // Server creation (authenticated, one server per account)
  // -------------------------------------------------------------------------

  router.post('/v1/servers', async (ctx) => {
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.create', 30, session.accountId);
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);
    const input = validateCreateServerBody(value);

    return runIdempotent(ctx, {
      scope: 'servers.create',
      accountId: session.accountId,
      requestBody: raw,
      handler: async (handlerCtx) => {
        const existing = await first(
          handlerCtx.db,
          'SELECT id FROM servers WHERE owner_account_id = ?',
          session.accountId,
        );
        if (existing) throw new ApiError('conflict', 'Account already owns a server');

        const now = handlerCtx.now();
        const nowText = nowIso(now);
        const serverId = uuidv7(now.getTime());
        const membershipId = uuidv7(now.getTime());
        // Legacy servers.secret_hash is NOT NULL; B-03 host auth uses host_tokens.
        const legacySecretHash = await sha256Hex(randomToken());

        try {
          await handlerCtx.db.batch([
            handlerCtx.db
              .prepare(
                `INSERT INTO servers
                   (id, owner_account_id, name, description, region, status, secret_hash,
                    discovery_visible, livekit_url, ice_servers_json, created_at, updated_at)
                 VALUES (?, ?, ?, ?, ?, 'active', ?, 1, ?, '[]', ?, ?)`,
              )
              .bind(
                serverId,
                session.accountId,
                input.name,
                input.description,
                input.region,
                legacySecretHash,
                PLACEHOLDER_LIVEKIT_URL,
                nowText,
                nowText,
              ),
            handlerCtx.db
              .prepare(
                `INSERT INTO server_memberships (id, server_id, account_id, role, status, created_at, updated_at)
                 VALUES (?, ?, ?, 'owner', 'active', ?, ?)`,
              )
              .bind(membershipId, serverId, session.accountId, nowText, nowText),
            handlerCtx.db
              .prepare(
                `INSERT INTO server_heartbeats (server_id, status, recovery_count, updated_at)
                 VALUES (?, 'offline', 0, ?)`,
              )
              .bind(serverId, nowText),
          ]);
        } catch (error) {
          if (isUniqueConstraintError(error)) {
            throw new ApiError('conflict', 'Account already owns a server');
          }
          if (isCheckConstraintError(error)) {
            throw new ApiError('validation_error', 'Server creation payload violates constraints');
          }
          throw error;
        }

        const enrollment = await issueEnrollmentToken(handlerCtx, serverId, {
          ttlSeconds: ENROLLMENT_TTL_SECONDS,
        });

        await audit(handlerCtx, {
          accountId: session.accountId,
          role: 'owner',
          action: 'server.create',
          targetType: 'server',
          targetId: serverId,
          serverId,
          details: { name: input.name },
        });

        const row = await loadServerWithHeartbeat(handlerCtx, serverId);
        return {
          status: 201,
          body: {
            server: renderServer(row, nowText),
            enrollmentToken: enrollment.token,
            enrollmentExpiresAt: enrollment.expiresAt,
          },
        };
      },
    });
  });

  // -------------------------------------------------------------------------
  // Host enrollment (one-time enrollment token; registered before :serverId)
  // -------------------------------------------------------------------------

  router.post('/v1/servers/register', async (ctx) => {
    requireIdempotencyKey(ctx.request);
    applyRateLimit(ctx, 'servers.register', 60);
    const enrollment = await requireEnrollmentToken(ctx);
    const body = await readJsonBody(ctx.request);
    const input = validateHostEnrollBody(body);

    const now = ctx.now();
    const nowText = nowIso(now);

    if (!enrollment.server_id) {
      throw new ApiError('unauthorized', 'Enrollment token is not bound to a server');
    }
    const server = await first(
      ctx.db,
      'SELECT id, owner_account_id, status, ice_servers_json FROM servers WHERE id = ?',
      enrollment.server_id,
    );
    if (!server || server.status === 'deleted') throw ApiError.notFound('Server not found');
    if (server.status !== 'active') throw new ApiError('forbidden', 'Server is not active');

    // Atomic single-use consumption: concurrent replays see changes === 0.
    const consumed = await run(
      ctx.db,
      `UPDATE server_enrollment_tokens
          SET consumed_at = ?
        WHERE token_hash = ? AND consumed_at IS NULL AND expires_at > ?`,
      nowText,
      enrollment.token_hash,
      nowText,
    );
    if ((consumed?.meta?.changes ?? 0) === 0) {
      const fresh = await first(
        ctx.db,
        'SELECT consumed_at, expires_at FROM server_enrollment_tokens WHERE token_hash = ?',
        enrollment.token_hash,
      );
      if (!fresh) throw new ApiError('unauthorized', 'Invalid enrollment token');
      if (fresh.consumed_at !== null) {
        throw new ApiError('conflict', 'Enrollment token has already been used');
      }
      throw new ApiError('expired', 'Enrollment token has expired');
    }

    const expiresAt = addSecondsIso(now, HOST_TOKEN_TTL_SECONDS);
    // Defensive: a server may hold at most one active host token.
    await run(
      ctx.db,
      `UPDATE host_tokens SET status = 'revoked', rotated_at = ? WHERE server_id = ? AND status = 'active'`,
      nowText,
      server.id,
    );

    let issued;
    try {
      issued = await issueHostToken(ctx, server.id, { expiresAt });
    } catch (error) {
      if (isUniqueConstraintError(error)) {
        throw new ApiError('conflict', 'Server already has an active host token');
      }
      throw error;
    }

    await run(
      ctx.db,
      'UPDATE servers SET livekit_url = ?, updated_at = ? WHERE id = ?',
      input.livekitUrl,
      nowText,
      server.id,
    );

    await writeAuditLog(ctx, {
      actorAccountId: null,
      actor: { type: 'host', serverId: server.id },
      action: 'server.host_enroll',
      targetType: 'server',
      targetId: server.id,
      serverId: server.id,
      result: 'success',
      details: { livekitUrl: input.livekitUrl },
    });

    return ctx.json(
      {
        serverId: server.id,
        hostToken: issued.token,
        hostTokenExpiresAt: expiresAt,
        livekitUrl: input.livekitUrl,
        iceServers: parseIceServers(server.ice_servers_json),
      },
      { status: 200 },
    );
  });

  // -------------------------------------------------------------------------
  // My servers (authenticated; membership-scoped, ignores discovery/heartbeat)
  // -------------------------------------------------------------------------

  router.get('/v1/servers/mine', async (ctx) => {
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.mine', 120, session.accountId);
    const nowText = nowIso(ctx.now());

    const rows = await all(
      ctx.db,
      `SELECT ${SERVER_COLUMNS}, m.role AS membership_role
         FROM server_memberships m
         JOIN servers s ON s.id = m.server_id
         LEFT JOIN server_heartbeats h ON h.server_id = s.id
        WHERE m.account_id = ?
          AND m.status = 'active'
          AND s.status = 'active'
        ORDER BY CASE m.role WHEN 'owner' THEN 0 ELSE 1 END ASC,
                 m.created_at DESC,
                 s.id DESC`,
      session.accountId,
    );

    const items = rows.map((row) => ({
      server: renderServer(row, nowText),
      role: row.membership_role,
    }));
    return ctx.json({ items, nextCursor: null, hasMore: false });
  });

  // -------------------------------------------------------------------------
  // Public server metadata
  // -------------------------------------------------------------------------

  router.get('/v1/servers/:serverId', async (ctx) => {
    applyRateLimit(ctx, 'servers.get', 240);
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const row = await loadServerWithHeartbeat(ctx, serverId);
    const nowText = nowIso(ctx.now());

    const publiclyVisible = row && row.status === 'active' && row.discovery_visible;
    if (!publiclyVisible) {
      // Active members may read their own hidden / offline servers; non-members
      // receive the same 404 as a non-existent server (no existence leak).
      const session = await resolveSession(ctx, { required: false });
      let member = null;
      if (session) {
        const membership = await loadMembership(ctx, serverId, session.accountId);
        if (
          membership &&
          membership.status === 'active' &&
          (membership.banned_until_at === null || membership.banned_until_at <= nowText)
        ) {
          member = membership;
        }
      }
      if (!member || !row || row.status !== 'active') {
        throw ApiError.notFound('Server not found');
      }
    }
    return ctx.json(renderServer(row, nowText));
  });

  // -------------------------------------------------------------------------
  // Owner: update / delete server
  // -------------------------------------------------------------------------

  router.patch('/v1/servers/:serverId', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.patch', 120, session.accountId);
    const { auth, membership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner'],
    });

    const body = await readJsonBody(ctx.request);
    const { updates, fields } = validateUpdateServerBody(body);
    const nowText = nowIso(ctx.now());

    if (fields.length > 0) {
      const clauses = [];
      const params = [];
      for (const [column, value] of Object.entries(updates)) {
        clauses.push(`${column} = ?`);
        params.push(value);
      }
      clauses.push('updated_at = ?');
      params.push(nowText);
      params.push(serverId);
      try {
        await run(ctx.db, `UPDATE servers SET ${clauses.join(', ')} WHERE id = ?`, ...params);
      } catch (error) {
        if (isUniqueConstraintError(error)) {
          throw new ApiError('conflict', 'Server update conflicts with an existing resource');
        }
        if (isCheckConstraintError(error)) {
          throw new ApiError('validation_error', 'Server update violates constraints');
        }
        throw error;
      }
      await audit(ctx, {
        accountId: auth.accountId,
        role: membership.role,
        action: 'server.update',
        targetType: 'server',
        targetId: serverId,
        serverId,
        details: { fields },
      });
    }

    const row = await loadServerWithHeartbeat(ctx, serverId);
    return ctx.json(renderServer(row, nowText));
  });

  router.delete('/v1/servers/:serverId', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.delete', 60, session.accountId);
    const { auth, membership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner'],
    });
    const nowText = nowIso(ctx.now());

    await ctx.db.batch([
      ctx.db
        .prepare(`UPDATE servers SET status = 'deleted', deleted_at = ?, updated_at = ? WHERE id = ?`)
        .bind(nowText, nowText, serverId),
      ctx.db
        .prepare(`UPDATE host_tokens SET status = 'revoked', rotated_at = ? WHERE server_id = ? AND status = 'active'`)
        .bind(nowText, serverId),
      ctx.db
        .prepare(
          `UPDATE server_heartbeats
              SET status = 'offline',
                  offline_since_at = COALESCE(offline_since_at, expires_at),
                  updated_at = ?
            WHERE server_id = ?`,
        )
        .bind(nowText, serverId),
    ]);

    await audit(ctx, {
      accountId: auth.accountId,
      role: membership.role,
      action: 'server.delete',
      targetType: 'server',
      targetId: serverId,
      serverId,
      details: { softDelete: true },
    });

    return ctx.empty(204);
  });

  // -------------------------------------------------------------------------
  // Host heartbeat (HostBearer; Idempotency-Key not required)
  // -------------------------------------------------------------------------

  router.post('/v1/servers/:serverId/heartbeat', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const host = await requireHostToken(ctx, serverId);
    applyRateLimit(ctx, 'servers.heartbeat', 600, serverId);
    const body = await readJsonBody(ctx.request);

    assertKnownKeys(body, 'body', ['livekitHealthy', 'serverTime', 'onlineUsers', 'activeRooms']);
    if (!('livekitHealthy' in body)) throw ApiError.validation('body.livekitHealthy', 'is required');
    if (!('serverTime' in body)) throw ApiError.validation('body.serverTime', 'is required');
    const livekitHealthy = assertBoolean(body.livekitHealthy, 'body.livekitHealthy');
    normalizeRfc3339Utc(body.serverTime, 'body.serverTime');
    let onlineUsers = null;
    if ('onlineUsers' in body) {
      onlineUsers = assertInteger(body.onlineUsers, 'body.onlineUsers', { min: 0 });
    }
    if ('activeRooms' in body) {
      assertInteger(body.activeRooms, 'body.activeRooms', { min: 0 });
    }

    const now = ctx.now();
    const nowText = nowIso(now);
    const expiresAt = addSecondsIso(now, HEARTBEAT_TTL_SECONDS);
    const reason = livekitHealthy ? null : 'livekit_unhealthy';

    // Single atomic upsert: recovery_count/last_recovered_at only advance when
    // the previous heartbeat was not online-and-unexpired (offline/expired/stale).
    const heartbeatStmt = ctx.db
      .prepare(
        `INSERT INTO server_heartbeats
           (server_id, status, last_heartbeat_at, expires_at, offline_since_at,
            recovery_count, last_recovered_at, last_auth_key_hash, last_status_reason, updated_at)
         VALUES (?, 'online', ?, ?, NULL, 1, ?, ?, ?, ?)
         ON CONFLICT(server_id) DO UPDATE SET
           recovery_count = server_heartbeats.recovery_count +
             CASE WHEN server_heartbeats.status = 'online'
                       AND server_heartbeats.expires_at IS NOT NULL
                       AND server_heartbeats.expires_at > ?
                  THEN 0 ELSE 1 END,
           last_recovered_at = CASE WHEN server_heartbeats.status = 'online'
                                         AND server_heartbeats.expires_at IS NOT NULL
                                         AND server_heartbeats.expires_at > ?
                                    THEN server_heartbeats.last_recovered_at
                                    ELSE excluded.last_recovered_at END,
           status = 'online',
           last_heartbeat_at = excluded.last_heartbeat_at,
           expires_at = excluded.expires_at,
           offline_since_at = NULL,
           last_auth_key_hash = excluded.last_auth_key_hash,
           last_status_reason = excluded.last_status_reason,
           updated_at = excluded.updated_at`,
      )
      .bind(serverId, nowText, expiresAt, nowText, host.tokenHash, reason, nowText, nowText, nowText);

    const serversStmt =
      onlineUsers === null
        ? ctx.db.prepare('UPDATE servers SET updated_at = ? WHERE id = ?').bind(nowText, serverId)
        : ctx.db
            .prepare('UPDATE servers SET online_user_count = ?, updated_at = ? WHERE id = ?')
            .bind(onlineUsers, nowText, serverId);

    // Sliding host-token lifetime: a healthy host that keeps sending heartbeats
    // retains its credential without owner intervention. If the host stays
    // offline past the TTL the token genuinely expires and the owner must
    // rotate it via /rotate-host-token; the raw token is never re-issued here.
    const hostTokenExpiresAt = addSecondsIso(now, HOST_TOKEN_TTL_SECONDS);
    const hostTokenStmt = ctx.db
      .prepare(
        `UPDATE host_tokens
            SET expires_at = ?
          WHERE server_id = ? AND token_hash = ? AND status = 'active'`,
      )
      .bind(hostTokenExpiresAt, serverId, host.tokenHash);

    await ctx.db.batch([heartbeatStmt, serversStmt, hostTokenStmt]);

    return ctx.json({
      serverId,
      status: 'online',
      nextHeartbeatSeconds: HEARTBEAT_INTERVAL_SECONDS,
      serverTime: nowText,
    });
  });

  // -------------------------------------------------------------------------
  // Owner: rotate host token (Idempotency-Key required)
  // -------------------------------------------------------------------------

  router.post('/v1/servers/:serverId/rotate-host-token', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.rotate_host_token', 30, session.accountId);
    const { auth, membership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner'],
    });
    const { raw } = await readJsonBodyWithRaw(ctx.request);

    return runIdempotent(ctx, {
      scope: `servers.rotate_host_token:${serverId}`,
      accountId: session.accountId,
      requestBody: raw,
      handler: async (handlerCtx) => {
        const now = handlerCtx.now();
        const nowText = nowIso(now);
        const expiresAt = addSecondsIso(now, HOST_TOKEN_TTL_SECONDS);

        await run(
          handlerCtx.db,
          `UPDATE host_tokens SET status = 'revoked', rotated_at = ? WHERE server_id = ? AND status = 'active'`,
          nowText,
          serverId,
        );
        let issued;
        try {
          issued = await issueHostToken(handlerCtx, serverId, { expiresAt });
        } catch (error) {
          if (isUniqueConstraintError(error)) {
            throw new ApiError('conflict', 'Host token rotation conflict');
          }
          throw error;
        }

        await writeAuditLog(handlerCtx, {
          actorAccountId: auth.accountId,
          actor: { accountId: auth.accountId, role: membership.role },
          action: 'host_token.rotate',
          targetType: 'host_token',
          targetId: issued.id,
          serverId,
          result: 'success',
          details: { rotatedAt: nowText },
        });

        return {
          status: 200,
          body: {
            serverId,
            hostToken: issued.token,
            hostTokenExpiresAt: expiresAt,
          },
        };
      },
    });
  });

  // -------------------------------------------------------------------------
  // Server members (server-member list, owner/admin role & kick)
  // -------------------------------------------------------------------------

  router.get('/v1/servers/:serverId/members', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.members.list', 240, session.accountId);
    await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner', 'admin', 'member'],
    });

    const { limit, cursor } = parsePagination(ctx.url);
    const scope = `servers.members:${serverId}:${session.accountId}`;
    let cur = null;
    if (cursor !== null) {
      cur = decodeCursor(scope, cursor);
      if (typeof cur.createdAt !== 'string' || !isUuid7(cur.membershipId)) {
        throw new ApiError('bad_request', 'Invalid cursor');
      }
    }

    const base = `SELECT id, server_id, account_id, role, nickname, muted_until_at, banned_until_at, created_at
       FROM server_memberships
      WHERE server_id = ? AND status <> 'left'`;
    let rows;
    if (cur) {
      rows = await all(
        ctx.db,
        `${base}
           AND (created_at < ? OR (created_at = ? AND id < ?))
         ORDER BY created_at DESC, id DESC
         LIMIT ?`,
        serverId,
        cur.createdAt,
        cur.createdAt,
        cur.membershipId,
        limit + 1,
      );
    } else {
      rows = await all(
        ctx.db,
        `${base}
         ORDER BY created_at DESC, id DESC
         LIMIT ?`,
        serverId,
        limit + 1,
      );
    }

    const { items, hasMore } = paginate(rows, limit);
    const last = items[items.length - 1];
    const nextCursor =
      hasMore && last ? encodeCursor(scope, { createdAt: last.created_at, membershipId: last.id }) : null;
    return ctx.json({
      items: items.map(renderMember),
      nextCursor,
      hasMore,
    });
  });

  router.patch('/v1/servers/:serverId/members/:userId', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const userId = assertUuid7(ctx.params.userId, 'path.userId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.members.role', 120, session.accountId);
    const { auth, membership: actorMembership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner', 'admin'],
    });

    const body = await readJsonBody(ctx.request);
    assertKnownKeys(body, 'body', ['role']);
    if (!('role' in body)) throw ApiError.validation('body.role', 'is required');
    const role = assertEnum(body.role, 'body.role', ['owner', 'admin', 'member', 'guest']);
    if (role === 'guest') {
      throw ApiError.validation('body.role', 'guest role is not assignable to a server membership');
    }
    if (role === 'owner') {
      throw new ApiError('forbidden', 'Ownership cannot be granted through member role updates');
    }

    const target = await loadMembership(ctx, serverId, userId);
    if (!target) throw ApiError.notFound('Member not found');
    assertModerationTargetAllowed(actorMembership, target);
    if (target.status !== 'active') {
      throw new ApiError('conflict', 'Membership is not active');
    }

    const nowText = nowIso(ctx.now());
    if (target.role !== role) {
      await run(
        ctx.db,
        `UPDATE server_memberships SET role = ?, updated_at = ? WHERE id = ? AND server_id = ?`,
        role,
        nowText,
        target.id,
        serverId,
      );
      await audit(ctx, {
        accountId: auth.accountId,
        role: actorMembership.role,
        action: 'server.member_role_update',
        targetType: 'server_membership',
        targetId: userId,
        serverId,
        details: { fromRole: target.role, toRole: role },
      });
    }

    const updated = await loadMembership(ctx, serverId, userId);
    return ctx.json(renderMember(updated));
  });

  router.delete('/v1/servers/:serverId/members/:userId', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const userId = assertUuid7(ctx.params.userId, 'path.userId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.members.kick', 120, session.accountId);
    const { auth, membership: actorMembership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner', 'admin'],
    });

    const target = await loadMembership(ctx, serverId, userId);
    if (!target) throw ApiError.notFound('Member not found');
    assertModerationTargetAllowed(actorMembership, target);
    if (target.status === 'left') throw ApiError.notFound('Member not found');

    const nowText = nowIso(ctx.now());
    await ctx.db.batch([
      ctx.db
        .prepare(`UPDATE server_memberships SET status = 'left', updated_at = ? WHERE id = ? AND server_id = ?`)
        .bind(nowText, target.id, serverId),
      ctx.db
        .prepare(`DELETE FROM channel_members WHERE server_id = ? AND account_id = ?`)
        .bind(serverId, userId),
      ctx.db
        .prepare(`DELETE FROM channel_whitelist WHERE server_id = ? AND account_id = ?`)
        .bind(serverId, userId),
    ]);

    const revocation = await revokeMedia(ctx, { serverId, identity: userId, action: 'kick' });

    await audit(ctx, {
      accountId: auth.accountId,
      role: actorMembership.role,
      action: 'server.member_kick',
      targetType: 'server_membership',
      targetId: userId,
      serverId,
      details: {
        role: target.role,
        mediaRevocation: revocation.status,
        mediaRevocationReason: revocation.reason,
      },
    });

    return ctx.empty(204);
  });

  // -------------------------------------------------------------------------
  // Persistent server bans (owner-or-admin, Idempotency-Key on create)
  // -------------------------------------------------------------------------

  router.post('/v1/servers/:serverId/bans', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.moderation', 120, session.accountId);
    const { auth, membership: actorMembership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner', 'admin'],
    });
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);
    const nowText = nowIso(ctx.now());
    const input = validateModerationBody(value, nowText);

    return runIdempotent(ctx, {
      scope: `servers.ban:${serverId}`,
      accountId: session.accountId,
      requestBody: raw,
      handler: async (handlerCtx) => {
        const createdAt = nowIso(handlerCtx.now());
        const target = await loadMembership(handlerCtx, serverId, input.userId);
        if (!target) throw ApiError.notFound('Member not found');
        assertModerationTargetAllowed(actorMembership, target);

        const bannedUntil = input.expiresAt ?? null;
        await run(
          handlerCtx.db,
          `UPDATE server_memberships
              SET status = 'banned', banned_until_at = ?, updated_at = ?
            WHERE id = ? AND server_id = ?`,
          bannedUntil,
          createdAt,
          target.id,
          serverId,
        );

        const revocation = await revokeMedia(handlerCtx, {
          serverId,
          identity: target.account_id,
          action: 'ban',
        });

        const recordId = await audit(handlerCtx, {
          accountId: auth.accountId,
          role: actorMembership.role,
          action: 'server.ban',
          targetType: 'server_membership',
          targetId: target.account_id,
          serverId,
          details: {
            targetRole: target.role,
            reason: input.reason,
            expiresAt: bannedUntil,
            mediaRevocation: revocation.status,
            mediaRevocationReason: revocation.reason,
          },
        });

        return {
          status: 201,
          body: {
            recordId,
            serverId,
            userId: target.account_id,
            action: 'ban',
            reason: input.reason,
            expiresAt: bannedUntil,
            createdBy: auth.accountId,
            createdAt,
          },
        };
      },
    });
  });

  router.delete('/v1/servers/:serverId/bans/:userId', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const userId = assertUuid7(ctx.params.userId, 'path.userId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.moderation', 120, session.accountId);
    const { auth, membership: actorMembership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner', 'admin'],
    });

    const target = await loadMembership(ctx, serverId, userId);
    if (!target) throw ApiError.notFound('Member not found');
    assertModerationTargetAllowed(actorMembership, target);
    if (target.status !== 'banned' && target.banned_until_at === null) {
      throw ApiError.notFound('No active ban for this member');
    }

    const nowText = nowIso(ctx.now());
    await run(
      ctx.db,
      `UPDATE server_memberships
          SET status = 'active', banned_until_at = NULL, updated_at = ?
        WHERE id = ? AND server_id = ?`,
      nowText,
      target.id,
      serverId,
    );

    await audit(ctx, {
      accountId: auth.accountId,
      role: actorMembership.role,
      action: 'server.unban',
      targetType: 'server_membership',
      targetId: userId,
      serverId,
      details: { previousExpiresAt: target.banned_until_at },
    });

    return ctx.empty(204);
  });

  // -------------------------------------------------------------------------
  // Persistent server mutes (owner-or-admin, Idempotency-Key on create)
  // -------------------------------------------------------------------------

  router.post('/v1/servers/:serverId/mutes', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.moderation', 120, session.accountId);
    const { auth, membership: actorMembership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner', 'admin'],
    });
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);
    const nowText = nowIso(ctx.now());
    const input = validateModerationBody(value, nowText);

    return runIdempotent(ctx, {
      scope: `servers.mute:${serverId}`,
      accountId: session.accountId,
      requestBody: raw,
      handler: async (handlerCtx) => {
        const createdAt = nowIso(handlerCtx.now());
        const target = await loadMembership(handlerCtx, serverId, input.userId);
        if (!target) throw ApiError.notFound('Member not found');
        assertModerationTargetAllowed(actorMembership, target);

        const mutedUntil = input.expiresAt ?? INDEFINITE_UNTIL;
        await run(
          handlerCtx.db,
          `UPDATE server_memberships
              SET muted_until_at = ?, updated_at = ?
            WHERE id = ? AND server_id = ?`,
          mutedUntil,
          createdAt,
          target.id,
          serverId,
        );

        const revocation = await revokeMedia(handlerCtx, {
          serverId,
          identity: target.account_id,
          action: 'mute',
        });

        const recordId = await audit(handlerCtx, {
          accountId: auth.accountId,
          role: actorMembership.role,
          action: 'server.mute',
          targetType: 'server_membership',
          targetId: target.account_id,
          serverId,
          details: {
            targetRole: target.role,
            reason: input.reason,
            expiresAt: mutedUntil,
            mediaRevocation: revocation.status,
            mediaRevocationReason: revocation.reason,
          },
        });

        return {
          status: 201,
          body: {
            recordId,
            serverId,
            userId: target.account_id,
            action: 'mute',
            reason: input.reason,
            expiresAt: mutedUntil,
            createdBy: auth.accountId,
            createdAt,
          },
        };
      },
    });
  });

  router.delete('/v1/servers/:serverId/mutes/:userId', async (ctx) => {
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const userId = assertUuid7(ctx.params.userId, 'path.userId');
    const session = await resolveSession(ctx);
    applyRateLimit(ctx, 'servers.moderation', 120, session.accountId);
    const { auth, membership: actorMembership } = await requireServerMember(ctx, serverId, {
      session,
      roles: ['owner', 'admin'],
    });

    const target = await loadMembership(ctx, serverId, userId);
    if (!target) throw ApiError.notFound('Member not found');
    assertModerationTargetAllowed(actorMembership, target);
    if (target.muted_until_at === null) {
      throw ApiError.notFound('No active mute for this member');
    }

    const nowText = nowIso(ctx.now());
    await run(
      ctx.db,
      `UPDATE server_memberships
          SET muted_until_at = NULL, updated_at = ?
        WHERE id = ? AND server_id = ?`,
      nowText,
      target.id,
      serverId,
    );

    const revocation = await revokeMedia(ctx, { serverId, identity: userId, action: 'unmute' });

    await audit(ctx, {
      accountId: auth.accountId,
      role: actorMembership.role,
      action: 'server.unmute',
      targetType: 'server_membership',
      targetId: userId,
      serverId,
      details: {
        previousMutedUntil: target.muted_until_at,
        mediaRevocation: revocation.status,
        mediaRevocationReason: revocation.reason,
      },
    });

    return ctx.empty(204);
  });
}
