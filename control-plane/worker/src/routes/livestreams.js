// Cross-server livestream directory domain (contract docs/contracts/paths/livestreams.yaml,
// schemas/livestream.json, schemas/livekitToken.json, schemas/requests.json).
//
// Scope:
//   GET  /v1/livestreams                                        (public directory)
//   GET  /v1/livestreams/:livestreamId                          (public metadata)
//   POST /v1/servers/:serverId/livestream-requests              (server-member, idempotent)
//   GET  /v1/servers/:serverId/livestream-requests              (owner-or-admin)
//   POST /v1/servers/:serverId/livestream-requests/:requestId/decision (owner-or-admin, idempotent)
//   POST /v1/livestreams/:livestreamId/heartbeat                (host-or-streamer)
//   POST /v1/livestreams/:livestreamId/end                      (host-or-streamer)
//   POST /v1/livestreams/:livestreamId/viewer-token             (authenticated, idempotent)
//   POST /v1/livestreams/:livestreamId/reports                  (authenticated, idempotent)
//
// All authorization is resolved from D1; client-supplied roles/serverIds are
// never trusted. Responses use the exact camelCase field sets from the schemas
// (`additionalProperties: false`).

import { ApiError } from '../http/errors.js';
import {
  assertBoolean,
  assertEnum,
  assertInteger,
  assertKnownKeys,
  assertString,
  assertUuid7,
  isRfc3339Utc,
  isUuid7,
  parsePagination,
  readJsonBody,
  readJsonBodyWithRaw,
  readBodyText,
} from '../http/validate.js';
import {
  OWNER_OR_ADMIN,
  SERVER_MEMBER_ROLES,
  requireHostToken,
  requireServerMember,
  resolveSession,
} from '../auth/sessions.js';
import { bearerToken, uuidv7 } from '../auth/tokens.js';
import {
  DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS,
  liveKitRoomName,
  readLiveKitCredentials,
  signLiveKitToken,
} from '../auth/livekit.js';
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
import { runIdempotent } from '../middleware/idempotency.js';
import { writeAuditLog } from '../audit.js';

const HTTPS_URL_RE = /^https:\/\/[^\s]+$/;
const WSS_URL_RE = /^wss:\/\/[^\s]+$/;
const COVER_MAX_LENGTH = 512;

// Livestream heartbeat cadence (contract example: nextHeartbeatSeconds = 15).
// A stream expires after three missed heartbeats; expires_at >= heartbeat_at
// satisfies the live_streams table CHECK.
const NEXT_HEARTBEAT_SECONDS = 15;
const LIVESTREAM_HEARTBEAT_TTL_SECONDS = NEXT_HEARTBEAT_SECONDS * 3;

const REQUEST_STATUSES = Object.freeze(['pending', 'approved', 'rejected']);
const VIEWER_COUNT_MAX = 1_000_000;
const DIRECTORY_CURSOR_SCOPE = 'livestreams.directory';

// Only `state='live' AND expires_at > now` on an active, publicly discoverable
// server enters the public directory (docs/DATA_MODEL.md §5).
const PUBLIC_LISTING_FILTER = `ls.state = 'live'
   AND ls.expires_at IS NOT NULL
   AND ls.expires_at > ?
   AND s.status = 'active'
   AND s.discovery_visible = 1`;

// Public URL exposure: `cover_storage_key` stores the validated HTTPS cover URL
// (the schema only accepts an https URL or null; no public CDN base is defined).
function coverUrlFromStorageKey(key) {
  if (typeof key !== 'string' || key.length === 0 || key.length > COVER_MAX_LENGTH) return null;
  return HTTPS_URL_RE.test(key) ? key : null;
}

function parseCoverUrl(value, field = 'body.coverUrl') {
  if (value === undefined || value === null) return null;
  if (typeof value !== 'string' || value.length > COVER_MAX_LENGTH || !HTTPS_URL_RE.test(value)) {
    throw ApiError.validation(field, 'must be an HTTPS URL of at most 512 characters');
  }
  return value;
}

function parseIceServers(jsonText) {
  let parsed;
  try {
    parsed = JSON.parse(jsonText ?? '[]');
  } catch {
    return [];
  }
  if (!Array.isArray(parsed)) return [];
  const result = [];
  for (const item of parsed) {
    if (item === null || typeof item !== 'object' || Array.isArray(item)) continue;
    if (!Array.isArray(item.urls) || item.urls.length === 0) continue;
    const urls = item.urls.filter((url) => typeof url === 'string' && /^stuns?:/.test(url));
    if (urls.length !== item.urls.length) continue;
    const entry = { urls };
    if (typeof item.username === 'string' && item.username.length <= 256) entry.username = item.username;
    if (typeof item.credential === 'string' && item.credential.length <= 512) entry.credential = item.credential;
    result.push(entry);
  }
  return result;
}

function mapLivestreamRow(row) {
  return {
    livestreamId: row.id,
    serverId: row.server_id,
    serverName: row.server_name,
    channelId: row.channel_id,
    title: row.title,
    coverUrl: coverUrlFromStorageKey(row.cover_storage_key),
    viewerCount: row.viewer_count,
    state: row.state,
    startedAt: row.started_at ?? null,
    endedAt: row.ended_at ?? null,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

function mapLivestreamRequestRow(row) {
  return {
    requestId: row.id,
    serverId: row.server_id,
    channelId: row.channel_id,
    applicantId: row.applicant_account_id,
    title: row.title,
    coverUrl: coverUrlFromStorageKey(row.cover_storage_key),
    status: row.status,
    reviewedBy: row.reviewed_by_account_id ?? null,
    reviewedAt: row.reviewed_at ?? null,
    reason: row.reason ?? null,
    createdAt: row.created_at,
  };
}

function mapLivestreamReportRow(row) {
  return {
    reportId: row.id,
    livestreamId: row.livestream_id,
    reporterId: row.reporter_account_id,
    reason: row.reason,
    status: row.status,
    createdAt: row.created_at,
  };
}

async function findLivestreamWithServer(ctx, livestreamId) {
  const row = await first(
    ctx.db,
    `SELECT ls.*, s.name AS server_name, s.status AS server_status
       FROM live_streams ls
       JOIN servers s ON s.id = ls.server_id
      WHERE ls.id = ?`,
    livestreamId,
  );
  if (!row) throw new ApiError('not_found', 'Livestream not found');
  return row;
}

/**
 * `host-or-streamer` (contract §2.7): accepts either an active Host Token bound
 * to the livestream's server or the streamer's own user Session
 * (`live_streams.host_account_id`). Missing credentials raise `unauthorized`.
 */
async function requireHostOrStreamer(ctx, stream) {
  const token = bearerToken(ctx.request);
  if (token === null) throw new ApiError('unauthorized', 'Authentication required');

  let hostError = null;
  try {
    const host = await requireHostToken(ctx, stream.server_id);
    return { kind: 'host', host, session: null };
  } catch (err) {
    if (!(err instanceof ApiError) || (err.code !== 'unauthorized' && err.code !== 'expired')) {
      throw err;
    }
    hostError = err;
  }

  let session;
  try {
    session = await resolveSession(ctx, { required: true });
  } catch (err) {
    if (hostError && hostError.code === 'expired') throw hostError;
    throw err;
  }
  if (stream.server_status !== 'active') throw new ApiError('forbidden', 'Server is not active');
  if (!stream.host_account_id || session.accountId !== stream.host_account_id) {
    throw new ApiError('forbidden', 'Only the host or the streamer may manage this livestream');
  }
  return { kind: 'session', host: null, session };
}

function auditActor(stream, actor) {
  if (actor.kind === 'host') {
    return {
      actorAccountId: null,
      actor: { type: 'host', serverId: stream.server_id, hostTokenId: actor.host.tokenId },
    };
  }
  return {
    actorAccountId: actor.session.accountId,
    actor: { accountId: actor.session.accountId, role: 'streamer' },
  };
}

export function registerLivestreamRoutes(router, deps) {
  void deps;

  // -------------------------------------------------------------------------
  // Public directory
  // -------------------------------------------------------------------------

  router.get('/v1/livestreams', async (ctx) => {
    ctx.rateLimit('livestreams.directory', { limit: 300, windowSeconds: 60 });
    const { limit, cursor } = parsePagination(ctx.url);
    const nowText = nowIso(ctx.now());
    const params = [nowText];
    let cursorClause = '';
    if (cursor !== null) {
      const decoded = decodeCursor(DIRECTORY_CURSOR_SCOPE, cursor);
      if (!isRfc3339Utc(decoded.h) || !isUuid7(decoded.i)) {
        throw new ApiError('bad_request', 'Invalid cursor for this resource');
      }
      cursorClause = ' AND (ls.heartbeat_at < ? OR (ls.heartbeat_at = ? AND ls.id < ?))';
      params.push(decoded.h, decoded.h, decoded.i);
    }
    params.push(limit + 1);
    const rows = await all(
      ctx.db,
      `SELECT ls.id, ls.server_id, ls.channel_id, ls.title, ls.cover_storage_key,
              ls.viewer_count, ls.state, ls.started_at, ls.ended_at, ls.created_at,
              ls.updated_at, ls.heartbeat_at, s.name AS server_name
         FROM live_streams ls
         JOIN servers s ON s.id = ls.server_id
        WHERE ${PUBLIC_LISTING_FILTER}${cursorClause}
        ORDER BY ls.heartbeat_at DESC, ls.id DESC
        LIMIT ?`,
      ...params,
    );
    const page = paginate(rows, limit);
    let nextCursor = null;
    if (page.hasMore && page.items.length > 0) {
      const last = page.items[page.items.length - 1];
      nextCursor = encodeCursor(DIRECTORY_CURSOR_SCOPE, { h: last.heartbeat_at, i: last.id });
    }
    return ctx.json({
      items: page.items.map(mapLivestreamRow),
      nextCursor,
      hasMore: page.hasMore,
    });
  });

  router.get('/v1/livestreams/:livestreamId', async (ctx) => {
    ctx.rateLimit('livestreams.get', { limit: 300, windowSeconds: 60 });
    const livestreamId = assertUuid7(ctx.params.livestreamId, 'path.livestreamId');
    const nowText = nowIso(ctx.now());
    const row = await first(
      ctx.db,
      `SELECT ls.id, ls.server_id, ls.channel_id, ls.title, ls.cover_storage_key,
              ls.viewer_count, ls.state, ls.started_at, ls.ended_at, ls.created_at,
              ls.updated_at, s.name AS server_name
         FROM live_streams ls
         JOIN servers s ON s.id = ls.server_id
        WHERE ls.id = ? AND ${PUBLIC_LISTING_FILTER}`,
      livestreamId,
      nowText,
    );
    if (!row) throw new ApiError('not_found', 'Livestream not found');
    return ctx.json(mapLivestreamRow(row));
  });

  // -------------------------------------------------------------------------
  // Member applications
  // -------------------------------------------------------------------------

  router.post('/v1/servers/:serverId/livestream-requests', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('livestreams.request.create', {
      limit: 120,
      windowSeconds: 60,
      key: session.accountId,
    });
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const { value: body, raw } = await readJsonBodyWithRaw(ctx.request);
    assertKnownKeys(body, 'body', ['channelId', 'title', 'coverUrl']);
    const channelId = assertUuid7(body.channelId, 'body.channelId');
    const title = assertString(body.title, 'body.title', { min: 1, max: 120 });
    const coverUrl = parseCoverUrl(body.coverUrl);
    const { membership } = await requireServerMember(ctx, serverId, {
      session,
      roles: SERVER_MEMBER_ROLES,
    });

    return runIdempotent(ctx, {
      scope: 'livestream.request.create',
      accountId: session.accountId,
      requestBody: raw,
      handler: async () => {
        const channel = await first(
          ctx.db,
          'SELECT id, server_id, status FROM channels WHERE id = ? AND server_id = ?',
          channelId,
          serverId,
        );
        if (!channel) throw new ApiError('not_found', 'Channel not found');
        if (channel.status !== 'active') throw new ApiError('conflict', 'Channel is not active');

        const now = ctx.now();
        const nowText = nowIso(now);
        const requestId = uuidv7(now.getTime());
        await run(
          ctx.db,
          `INSERT INTO livestream_requests
             (id, server_id, channel_id, applicant_account_id, title, cover_storage_key, status, created_at)
           VALUES (?, ?, ?, ?, ?, ?, 'pending', ?)`,
          requestId,
          serverId,
          channelId,
          session.accountId,
          title,
          coverUrl,
          nowText,
        );
        await writeAuditLog(ctx, {
          actorAccountId: session.accountId,
          actor: { accountId: session.accountId, role: membership.role, serverId },
          action: 'livestream_request.create',
          targetType: 'livestream_request',
          targetId: requestId,
          serverId,
          channelId,
          details: { channelId, status: 'pending' },
        });
        const row = await first(ctx.db, 'SELECT * FROM livestream_requests WHERE id = ?', requestId);
        return { status: 201, body: mapLivestreamRequestRow(row) };
      },
    });
  });

  router.get('/v1/servers/:serverId/livestream-requests', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('livestreams.request.list', {
      limit: 300,
      windowSeconds: 60,
      key: session.accountId,
    });
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const { limit, cursor } = parsePagination(ctx.url);
    const rawStatus = ctx.url.searchParams.get('status');
    let status = null;
    if (rawStatus !== null) status = assertEnum(rawStatus, 'query.status', REQUEST_STATUSES);

    await requireServerMember(ctx, serverId, { session, roles: OWNER_OR_ADMIN });

    const scope = `livestream.requests:${serverId}:${status ?? 'all'}:${session.accountId}`;
    let where = 'r.server_id = ?';
    const params = [serverId];
    if (status !== null) {
      where += ' AND r.status = ?';
      params.push(status);
    }
    if (cursor !== null) {
      const decoded = decodeCursor(scope, cursor);
      if (!isRfc3339Utc(decoded.c) || !isUuid7(decoded.i)) {
        throw new ApiError('bad_request', 'Invalid cursor for this resource');
      }
      where += ' AND (r.created_at < ? OR (r.created_at = ? AND r.id < ?))';
      params.push(decoded.c, decoded.c, decoded.i);
    }
    params.push(limit + 1);
    const rows = await all(
      ctx.db,
      `SELECT r.id, r.server_id, r.channel_id, r.applicant_account_id, r.title,
              r.cover_storage_key, r.status, r.reviewed_by_account_id, r.reviewed_at,
              r.reason, r.created_at
         FROM livestream_requests r
        WHERE ${where}
        ORDER BY r.created_at DESC, r.id DESC
        LIMIT ?`,
      ...params,
    );
    const page = paginate(rows, limit);
    let nextCursor = null;
    if (page.hasMore && page.items.length > 0) {
      const last = page.items[page.items.length - 1];
      nextCursor = encodeCursor(scope, { c: last.created_at, i: last.id });
    }
    return ctx.json({
      items: page.items.map(mapLivestreamRequestRow),
      nextCursor,
      hasMore: page.hasMore,
    });
  });

  router.post('/v1/servers/:serverId/livestream-requests/:requestId/decision', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('livestreams.request.decide', {
      limit: 120,
      windowSeconds: 60,
      key: session.accountId,
    });
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const requestId = assertUuid7(ctx.params.requestId, 'path.requestId');

    const { value: body, raw } = await readJsonBodyWithRaw(ctx.request);
    assertKnownKeys(body, 'body', ['approved', 'title', 'coverUrl', 'reason']);
    const approved = assertBoolean(body.approved, 'body.approved');
    let titleOverride;
    if (body.title !== undefined) {
      titleOverride = assertString(body.title, 'body.title', { min: 1, max: 120 });
    }
    const coverProvided = Object.prototype.hasOwnProperty.call(body, 'coverUrl');
    const coverOverride = coverProvided ? parseCoverUrl(body.coverUrl) : undefined;
    let reason = null;
    if (body.reason !== undefined && body.reason !== null) {
      reason = assertString(body.reason, 'body.reason', { min: 0, max: 280 });
    }

    const { membership } = await requireServerMember(ctx, serverId, {
      session,
      roles: OWNER_OR_ADMIN,
    });

    return runIdempotent(ctx, {
      scope: 'livestream.request.decide',
      accountId: session.accountId,
      requestBody: raw,
      handler: async () => {
        const existing = await first(
          ctx.db,
          'SELECT * FROM livestream_requests WHERE id = ? AND server_id = ?',
          requestId,
          serverId,
        );
        if (!existing) throw new ApiError('not_found', 'Livestream request not found');
        if (existing.status !== 'pending') {
          throw new ApiError('conflict', 'Livestream request has already been decided');
        }

        const now = ctx.now();
        const nowText = nowIso(now);
        const nextStatus = approved ? 'approved' : 'rejected';
        const update = await run(
          ctx.db,
          `UPDATE livestream_requests
              SET status = ?, reviewed_by_account_id = ?, reviewed_at = ?, reason = ?
            WHERE id = ? AND server_id = ? AND status = 'pending'`,
          nextStatus,
          session.accountId,
          nowText,
          reason,
          requestId,
          serverId,
        );
        if ((update?.meta?.changes ?? 0) === 0) {
          throw new ApiError('conflict', 'Livestream request has already been decided');
        }

        let livestream = null;
        let livestreamId = null;
        if (approved) {
          livestreamId = uuidv7(now.getTime());
          const effectiveTitle = titleOverride ?? existing.title;
          const effectiveCover = coverProvided ? coverOverride : existing.cover_storage_key;
          await run(
            ctx.db,
            `INSERT INTO live_streams
               (id, server_id, channel_id, request_id, host_account_id, title,
                cover_storage_key, viewer_count, state, approved_by_account_id,
                approved_at, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?, 0, 'approved', ?, ?, ?, ?)`,
            livestreamId,
            serverId,
            existing.channel_id,
            requestId,
            existing.applicant_account_id,
            effectiveTitle,
            effectiveCover,
            session.accountId,
            nowText,
            nowText,
            nowText,
          );
          const row = await first(
            ctx.db,
            `SELECT ls.*, s.name AS server_name
               FROM live_streams ls
               JOIN servers s ON s.id = ls.server_id
              WHERE ls.id = ?`,
            livestreamId,
          );
          livestream = mapLivestreamRow(row);
        }

        await writeAuditLog(ctx, {
          actorAccountId: session.accountId,
          actor: { accountId: session.accountId, role: membership.role, serverId },
          action: approved ? 'livestream_request.approve' : 'livestream_request.reject',
          targetType: 'livestream_request',
          targetId: requestId,
          serverId,
          channelId: existing.channel_id,
          details: { requestId, approved, livestreamId },
        });

        const updated = await first(
          ctx.db,
          'SELECT * FROM livestream_requests WHERE id = ?',
          requestId,
        );
        return {
          status: 200,
          body: { request: mapLivestreamRequestRow(updated), livestream },
        };
      },
    });
  });

  // -------------------------------------------------------------------------
  // Host / streamer lifecycle
  // -------------------------------------------------------------------------

  router.post('/v1/livestreams/:livestreamId/heartbeat', async (ctx) => {
    const livestreamId = assertUuid7(ctx.params.livestreamId, 'path.livestreamId');
    const stream = await findLivestreamWithServer(ctx, livestreamId);
    const actor = await requireHostOrStreamer(ctx, stream);
    ctx.rateLimit('livestreams.heartbeat', { limit: 300, windowSeconds: 60, key: stream.id });

    const body = await readJsonBody(ctx.request);
    assertKnownKeys(body, 'body', ['viewerCount']);
    let viewerCount = null;
    if (body.viewerCount !== undefined) {
      viewerCount = assertInteger(body.viewerCount, 'body.viewerCount', {
        min: 0,
        max: VIEWER_COUNT_MAX,
      });
    }
    if (stream.state !== 'approved' && stream.state !== 'live') {
      throw new ApiError('conflict', `Livestream in state '${stream.state}' cannot emit a heartbeat`);
    }

    const now = ctx.now();
    const nowText = nowIso(now);
    const expiresAt = addSecondsIso(now, LIVESTREAM_HEARTBEAT_TTL_SECONDS);
    const nextViewerCount = viewerCount ?? stream.viewer_count;
    const startedAt = stream.started_at ?? nowText;
    const transitioning = stream.state !== 'live';

    await run(
      ctx.db,
      `UPDATE live_streams
          SET state = 'live', heartbeat_at = ?, expires_at = ?, viewer_count = ?,
              started_at = ?, updated_at = ?
        WHERE id = ?`,
      nowText,
      expiresAt,
      nextViewerCount,
      startedAt,
      nowText,
      livestreamId,
    );

    if (transitioning) {
      const audit = auditActor(stream, actor);
      await writeAuditLog(ctx, {
        ...audit,
        action: 'livestream.start',
        targetType: 'live_stream',
        targetId: livestreamId,
        serverId: stream.server_id,
        channelId: stream.channel_id,
        details: { state: 'live', viewerCount: nextViewerCount },
      });
    }

    return ctx.json({
      livestreamId,
      viewerCount: nextViewerCount,
      nextHeartbeatSeconds: NEXT_HEARTBEAT_SECONDS,
      serverTime: nowText,
    });
  });

  router.post('/v1/livestreams/:livestreamId/end', async (ctx) => {
    const livestreamId = assertUuid7(ctx.params.livestreamId, 'path.livestreamId');
    const stream = await findLivestreamWithServer(ctx, livestreamId);
    const actor = await requireHostOrStreamer(ctx, stream);
    ctx.rateLimit('livestreams.end', { limit: 120, windowSeconds: 60, key: stream.id });

    if (stream.state === 'ended') return ctx.empty(204);

    const now = ctx.now();
    const nowText = nowIso(now);
    const update = await run(
      ctx.db,
      `UPDATE live_streams
          SET state = 'ended', ended_at = COALESCE(ended_at, ?), updated_at = ?
        WHERE id = ? AND state != 'ended'`,
      nowText,
      nowText,
      livestreamId,
    );
    if ((update?.meta?.changes ?? 0) > 0) {
      const audit = auditActor(stream, actor);
      await writeAuditLog(ctx, {
        ...audit,
        action: 'livestream.end',
        targetType: 'live_stream',
        targetId: livestreamId,
        serverId: stream.server_id,
        channelId: stream.channel_id,
        details: { previousState: stream.state },
      });
    }
    return ctx.empty(204);
  });

  // -------------------------------------------------------------------------
  // Viewer-only LiveKit token
  // -------------------------------------------------------------------------

  router.post('/v1/livestreams/:livestreamId/viewer-token', async (ctx) => {
    // Contract marks authenticated-or-guest; guest credentials are not issued in
    // this round, so a valid user Session is required (documented gap).
    const session = await resolveSession(ctx);
    ctx.rateLimit('livestreams.viewer_token', {
      limit: 180,
      windowSeconds: 60,
      key: session.accountId,
    });
    const livestreamId = assertUuid7(ctx.params.livestreamId, 'path.livestreamId');
    const raw = await readBodyText(ctx.request);

    return runIdempotent(ctx, {
      scope: 'livestream.viewer_token',
      accountId: session.accountId,
      requestBody: raw,
      handler: async () => {
        const row = await first(
          ctx.db,
          `SELECT ls.*, s.name AS server_name, s.status AS server_status,
                  s.discovery_visible, s.livekit_url, s.ice_servers_json
             FROM live_streams ls
             JOIN servers s ON s.id = ls.server_id
            WHERE ls.id = ?`,
          livestreamId,
        );
        if (!row) throw new ApiError('not_found', 'Livestream not found');
        if (row.server_status !== 'active' || row.discovery_visible !== 1) {
          throw new ApiError('not_found', 'Livestream not found');
        }
        const now = ctx.now();
        const nowText = nowIso(now);
        if (row.state !== 'live' || row.expires_at === null || row.expires_at <= nowText) {
          throw new ApiError('conflict', 'Livestream is not live');
        }
        if (typeof row.livekit_url !== 'string' || !WSS_URL_RE.test(row.livekit_url)) {
          throw new ApiError('conflict', 'Server LiveKit endpoint is not configured');
        }

        const { apiKey, apiSecret } = readLiveKitCredentials(ctx.env);
        const roomName = liveKitRoomName(row.server_id, row.channel_id);
        // Viewer prefix keeps viewer identities distinct from publisher identities.
        const identity = `viewer-${session.accountId}`;
        const signed = await signLiveKitToken({
          apiKey,
          apiSecret,
          identity,
          name: session.displayName,
          roomName,
          canPublish: false,
          canSubscribe: true,
          canPublishData: false,
          ttlSeconds: DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS,
          now,
        });

        return {
          status: 200,
          body: {
            token: signed.token,
            url: row.livekit_url,
            roomName,
            serverId: row.server_id,
            channelId: row.channel_id,
            userId: session.accountId,
            canPublish: false,
            canSubscribe: true,
            canPublishData: false,
            canUpdateOwnMetadata: false,
            expiresAt: signed.expiresAt,
            issuedAt: nowText,
            iceServers: parseIceServers(row.ice_servers_json),
          },
        };
      },
    });
  });

  // -------------------------------------------------------------------------
  // Reports
  // -------------------------------------------------------------------------

  router.post('/v1/livestreams/:livestreamId/reports', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('livestreams.report', {
      limit: 60,
      windowSeconds: 60,
      key: session.accountId,
    });
    const livestreamId = assertUuid7(ctx.params.livestreamId, 'path.livestreamId');
    const { value: body, raw } = await readJsonBodyWithRaw(ctx.request);
    assertKnownKeys(body, 'body', ['reason']);
    const reason = assertString(body.reason, 'body.reason', { min: 1, max: 280 });

    return runIdempotent(ctx, {
      scope: 'livestream.report',
      accountId: session.accountId,
      requestBody: raw,
      handler: async () => {
        const now = ctx.now();
        const nowText = nowIso(now);
        const stream = await first(
          ctx.db,
          `SELECT ls.id, ls.server_id, ls.channel_id, ls.state, ls.expires_at,
                  s.status AS server_status, s.discovery_visible
             FROM live_streams ls
             JOIN servers s ON s.id = ls.server_id
            WHERE ls.id = ?`,
          livestreamId,
        );
        if (
          !stream ||
          stream.server_status !== 'active' ||
          stream.discovery_visible !== 1 ||
          stream.state !== 'live' ||
          stream.expires_at === null ||
          stream.expires_at <= nowText
        ) {
          throw new ApiError('not_found', 'Livestream not found');
        }

        const existing = await first(
          ctx.db,
          `SELECT id FROM livestream_reports
            WHERE server_id = ? AND livestream_id = ? AND reporter_account_id = ?`,
          stream.server_id,
          livestreamId,
          session.accountId,
        );
        if (existing) throw new ApiError('conflict', 'You have already reported this livestream');

        const reportId = uuidv7(now.getTime());
        try {
          await run(
            ctx.db,
            `INSERT INTO livestream_reports
               (id, server_id, livestream_id, reporter_account_id, reason, status, created_at)
             VALUES (?, ?, ?, ?, ?, 'pending', ?)`,
            reportId,
            stream.server_id,
            livestreamId,
            session.accountId,
            reason,
            nowText,
          );
        } catch (err) {
          if (isUniqueConstraintError(err)) {
            throw new ApiError('conflict', 'You have already reported this livestream');
          }
          throw err;
        }

        await writeAuditLog(ctx, {
          actorAccountId: session.accountId,
          actor: { accountId: session.accountId },
          action: 'livestream_report.create',
          targetType: 'livestream_report',
          targetId: reportId,
          serverId: stream.server_id,
          channelId: stream.channel_id,
          details: { livestreamId, status: 'pending' },
        });

        const row = await first(ctx.db, 'SELECT * FROM livestream_reports WHERE id = ?', reportId);
        return { status: 201, body: mapLivestreamReportRow(row) };
      },
    });
  });
}
