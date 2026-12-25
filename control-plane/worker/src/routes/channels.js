// Channel domain routes (contract docs/contracts/paths/channels.yaml).
//
//   GET    /v1/servers/:serverId/channels          public-or-authenticated (visibility filtered)
//   POST   /v1/servers/:serverId/channels          owner-or-admin + Idempotency-Key
//   GET    /v1/channels/:channelId                 public-or-authenticated
//   PATCH  /v1/channels/:channelId                 owner-or-admin (channel's own server)
//   DELETE /v1/channels/:channelId                 owner-or-admin (soft delete)
//   POST   /v1/channels/:channelId/join            authenticated + Idempotency-Key
//   GET    /v1/channels/:channelId/members         authenticated (visibility checked)
//   GET    /v1/channels/:channelId/whitelist       owner-or-admin
//   PUT    /v1/channels/:channelId/whitelist       owner-or-admin (atomic replace)
//
// Implementation notes / documented gaps:
//   - `authenticated-or-guest` (join, members) has no frozen guest-credential
//     issuance endpoint or table yet, so a valid user Session is required
//     (missing credentials -> 401 unauthorized). No invented guest token format.
//   - Server role is always read from `server_memberships` for the channel's
//     own server; client-supplied roles / server ids are never trusted.
//   - Channel passwords are stored only as PBKDF2-SHA256 hashes
//     (`pbkdf2-sha256$100000$<salt>$<hash>`), never returned.
//   - `channels.description` <-> API `Channel.topic` (documented mapping
//     exception); `channels.max_members` NULL means unlimited.

import { ApiError } from '../http/errors.js';
import {
  OWNER_OR_ADMIN,
  loadMembership,
  requireServerMember,
  resolveSession,
  requireSession,
} from '../auth/sessions.js';
import { base64UrlDecode, base64UrlEncode, uuidv7 } from '../auth/tokens.js';
import {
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
  assertArray,
  assertBoolean,
  assertEnum,
  assertInteger,
  assertKnownKeys,
  assertString,
  assertUuid7,
  parsePagination,
  readJsonBody,
  readJsonBodyWithRaw,
} from '../http/validate.js';
import { runIdempotent } from '../middleware/idempotency.js';
import { writeAuditLog } from '../audit.js';

const CHANNEL_WRITE_KEYS = ['name', 'topic', 'visibility', 'password', 'whitelistEnabled', 'maxMembers'];
const VISIBILITIES = ['public', 'private'];
const DEFAULT_MAX_MEMBERS = 100;
const MAX_MAX_MEMBERS = 100_000;
const MAX_WHITELIST_ENTRIES = 1000;

const PBKDF2_PREFIX = 'pbkdf2-sha256';
const PBKDF2_ITERATIONS = 100_000;
const PBKDF2_SALT_BYTES = 16;
const PBKDF2_HASH_BITS = 256;

// ---------------------------------------------------------------------------
// Password hashing (PBKDF2-SHA256 via Web Crypto)
// ---------------------------------------------------------------------------

export async function hashChannelPassword(password) {
  const salt = new Uint8Array(PBKDF2_SALT_BYTES);
  crypto.getRandomValues(salt);
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(password),
    'PBKDF2',
    false,
    ['deriveBits'],
  );
  const bits = await crypto.subtle.deriveBits(
    { name: 'PBKDF2', salt, iterations: PBKDF2_ITERATIONS, hash: 'SHA-256' },
    keyMaterial,
    PBKDF2_HASH_BITS,
  );
  return `${PBKDF2_PREFIX}$${PBKDF2_ITERATIONS}$${base64UrlEncode(salt)}$${base64UrlEncode(new Uint8Array(bits))}`;
}

export async function verifyChannelPassword(password, storedHash) {
  if (typeof password !== 'string' || typeof storedHash !== 'string') return false;
  const parts = storedHash.split('$');
  if (parts.length !== 4 || parts[0] !== PBKDF2_PREFIX) return false;
  const iterations = Number(parts[1]);
  if (!Number.isInteger(iterations) || iterations < 1 || iterations > 1_000_000) return false;
  let salt;
  let expected;
  try {
    salt = base64UrlDecode(parts[2]);
    expected = base64UrlDecode(parts[3]);
  } catch {
    return false;
  }
  if (salt.length === 0 || expected.length === 0 || expected.length > 64) return false;
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(password),
    'PBKDF2',
    false,
    ['deriveBits'],
  );
  const derived = new Uint8Array(
    await crypto.subtle.deriveBits(
      { name: 'PBKDF2', salt, iterations, hash: 'SHA-256' },
      keyMaterial,
      expected.length * 8,
    ),
  );
  if (derived.length !== expected.length) return false;
  let diff = 0;
  for (let i = 0; i < derived.length; i += 1) diff |= derived[i] ^ expected[i];
  return diff === 0;
}

// ---------------------------------------------------------------------------
// Shared helpers (also imported by routes/livekit.js)
// ---------------------------------------------------------------------------

export function isFutureIso(timestamp, nowText) {
  return typeof timestamp === 'string' && timestamp.length > 0 && timestamp > nowText;
}

/** Maps a `channels` row to the contract Channel JSON (never exposes password_hash). */
export function channelToJson(row) {
  return {
    channelId: row.id,
    serverId: row.server_id,
    name: row.name,
    topic: row.description ?? '',
    visibility: row.visibility,
    passwordRequired: row.password_hash !== null && row.password_hash !== undefined,
    whitelistEnabled: Boolean(row.whitelist_enabled),
    maxMembers: row.max_members === null || row.max_members === undefined ? null : Number(row.max_members),
    createdBy: row.created_by_account_id,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

/**
 * Loads a channel joined with its server (status, livekit_url, ice_servers_json,
 * max_channels). Returns null when the channel does not exist; soft-deleted rows
 * are returned so callers can decide between 404 and other semantics.
 */
export async function loadChannelWithServer(ctx, channelId) {
  return first(
    ctx.db,
    `SELECT c.id, c.server_id, c.name, c.description, c.visibility, c.password_hash,
            c.whitelist_enabled, c.max_members, c.status, c.created_by_account_id,
            c.created_at, c.updated_at, c.deleted_at,
            s.status AS server_status, s.livekit_url, s.ice_servers_json, s.max_channels
       FROM channels c
       JOIN servers s ON s.id = c.server_id
      WHERE c.id = ?`,
    channelId,
  );
}

export async function findChannelMember(ctx, channelId, accountId) {
  return first(
    ctx.db,
    `SELECT server_id, channel_id, account_id, joined_at, muted_until_at
       FROM channel_members
      WHERE channel_id = ? AND account_id = ?`,
    channelId,
    accountId,
  );
}

/**
 * Visibility rule: public channels are visible to everyone; private channels
 * are visible only to active, non-banned members of the channel's server (this
 * includes channel members, since channel_members rows require a server
 * membership) and to server owner/admins. Anonymous callers never see private
 * channels.
 */
async function canViewPrivateChannel(ctx, channelRow, session) {
  if (!session) return false;
  const membership = await loadMembership(ctx, channelRow.server_id, session.accountId);
  if (!membership || membership.status !== 'active') return false;
  if (isFutureIso(membership.banned_until_at, nowIso(ctx.now()))) return false;
  return true;
}

async function selectChannelById(ctx, channelId) {
  return first(
    ctx.db,
    `SELECT id, server_id, name, description, visibility, password_hash, whitelist_enabled,
            max_members, status, created_by_account_id, created_at, updated_at, deleted_at
       FROM channels
      WHERE id = ?`,
    channelId,
  );
}

async function auditDeniedSafe(ctx, entry) {
  try {
    await writeAuditLog(ctx, { ...entry, result: 'denied' });
  } catch {
    // Audit failures must never mask the authorization denial itself.
  }
}

/** Validates ChannelWriteRequest fields present in `body` (unknown keys rejected). */
function parseChannelWriteBody(body, { requireName }) {
  assertKnownKeys(body, 'body', CHANNEL_WRITE_KEYS);
  const out = {};
  if (Object.prototype.hasOwnProperty.call(body, 'name')) {
    out.name = assertString(body.name, 'body.name', { min: 1, max: 64 });
  } else if (requireName) {
    throw ApiError.validation('body.name', 'is required');
  }
  if (Object.prototype.hasOwnProperty.call(body, 'topic')) {
    out.topic = assertString(body.topic, 'body.topic', { min: 0, max: 280 });
  }
  if (Object.prototype.hasOwnProperty.call(body, 'visibility')) {
    out.visibility = assertEnum(body.visibility, 'body.visibility', VISIBILITIES);
  }
  if (Object.prototype.hasOwnProperty.call(body, 'password')) {
    if (body.password === null) {
      out.password = null;
    } else {
      out.password = assertString(body.password, 'body.password', { min: 8, max: 128 });
    }
  }
  if (Object.prototype.hasOwnProperty.call(body, 'whitelistEnabled')) {
    out.whitelistEnabled = assertBoolean(body.whitelistEnabled, 'body.whitelistEnabled');
  }
  if (Object.prototype.hasOwnProperty.call(body, 'maxMembers')) {
    if (body.maxMembers === null) {
      out.maxMembers = null;
    } else {
      out.maxMembers = assertInteger(body.maxMembers, 'body.maxMembers', {
        min: 1,
        max: MAX_MAX_MEMBERS,
      });
    }
  }
  return out;
}

function parseJoinBody(body) {
  assertKnownKeys(body, 'body', ['channelPassword']);
  let channelPassword = null;
  if (Object.prototype.hasOwnProperty.call(body, 'channelPassword') && body.channelPassword !== null) {
    channelPassword = assertString(body.channelPassword, 'body.channelPassword', { min: 0, max: 128 });
  }
  return { channelPassword };
}

function pickLatestIso(a, b) {
  if (!a) return b ?? null;
  if (!b) return a;
  return a > b ? a : b;
}

// ---------------------------------------------------------------------------
// Route registration
// ---------------------------------------------------------------------------

export function registerChannelRoutes(router, deps) {
  void deps;

  // GET /v1/servers/{serverId}/channels --------------------------------------
  router.get('/v1/servers/:serverId/channels', async (ctx) => {
    ctx.rateLimit('channels.list', { limit: 300, windowSeconds: 60 });
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const session = await resolveSession(ctx, { required: false });
    const { limit, cursor } = parsePagination(ctx.url);

    const server = await first(ctx.db, 'SELECT id, status FROM servers WHERE id = ?', serverId);
    if (!server || server.status === 'deleted') throw ApiError.notFound('Server not found');
    if (server.status !== 'active') throw new ApiError('forbidden', 'Server is not active');

    const nowText = nowIso(ctx.now());
    const scope = `channels.list:${serverId}:${session ? `u:${session.accountId}` : 'anon'}`;
    const where = ['c.server_id = ?', "c.status = 'active'"];
    const params = [serverId];

    if (session) {
      where.push(`(
        c.visibility = 'public'
        OR EXISTS (SELECT 1 FROM channel_members cm WHERE cm.channel_id = c.id AND cm.account_id = ?)
        OR EXISTS (
          SELECT 1 FROM server_memberships sm
           WHERE sm.server_id = c.server_id AND sm.account_id = ?
             AND sm.status = 'active'
             AND (sm.banned_until_at IS NULL OR sm.banned_until_at <= ?)
        )
      )`);
      params.push(session.accountId, session.accountId, nowText);
    } else {
      where.push("c.visibility = 'public'");
    }

    if (cursor !== null) {
      const decoded = decodeCursor(scope, cursor);
      if (typeof decoded.t !== 'string' || typeof decoded.i !== 'string') {
        throw new ApiError('bad_request', 'Invalid cursor for this resource');
      }
      where.push('(c.created_at < ? OR (c.created_at = ? AND c.id < ?))');
      params.push(decoded.t, decoded.t, decoded.i);
    }

    const rows = await all(
      ctx.db,
      `SELECT c.id, c.server_id, c.name, c.description, c.visibility, c.password_hash,
              c.whitelist_enabled, c.max_members, c.status, c.created_by_account_id,
              c.created_at, c.updated_at
         FROM channels c
        WHERE ${where.join(' AND ')}
        ORDER BY c.created_at DESC, c.id DESC
        LIMIT ?`,
      ...params,
      limit + 1,
    );
    const { items: pageRows, hasMore } = paginate(rows, limit);
    let nextCursor = null;
    if (hasMore && pageRows.length > 0) {
      const last = pageRows[pageRows.length - 1];
      nextCursor = encodeCursor(scope, { t: last.created_at, i: last.id });
    }
    return ctx.json({ items: pageRows.map(channelToJson), nextCursor, hasMore });
  });

  // POST /v1/servers/{serverId}/channels -------------------------------------
  router.post('/v1/servers/:serverId/channels', async (ctx) => {
    const session = await requireSession(ctx);
    ctx.rateLimit('channels.create', { limit: 60, windowSeconds: 60, key: session.accountId });
    const serverId = assertUuid7(ctx.params.serverId, 'path.serverId');
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);

    return runIdempotent(ctx, {
      scope: 'channels.create',
      accountId: session.accountId,
      requestBody: raw,
      handler: async () => {
        const input = parseChannelWriteBody(value, { requireName: true });
        const { server, membership } = await requireServerMember(ctx, serverId, {
          session,
          roles: OWNER_OR_ADMIN,
        });
        const now = ctx.now();
        const nowText = nowIso(now);

        const countRow = await first(
          ctx.db,
          "SELECT COUNT(*) AS c FROM channels WHERE server_id = ? AND status != 'deleted'",
          serverId,
        );
        const channelCount = Number(countRow?.c ?? 0);
        const maxChannels = Number(server.max_channels ?? 50);
        if (channelCount >= maxChannels) {
          await auditDeniedSafe(ctx, {
            actorAccountId: session.accountId,
            actor: { accountId: session.accountId, role: membership.role },
            action: 'channel.create',
            targetType: 'channel',
            targetId: serverId,
            serverId,
            details: { reason: 'quota_exceeded', maxChannels },
          });
          throw new ApiError('quota_exceeded', 'Server channel limit reached', {
            details: { maxChannels },
          });
        }

        const duplicate = await first(
          ctx.db,
          'SELECT id FROM channels WHERE server_id = ? AND name = ? COLLATE NOCASE',
          serverId,
          input.name,
        );
        if (duplicate) {
          throw new ApiError('conflict', 'A channel with this name already exists');
        }

        const channelId = uuidv7(now.getTime());
        const passwordHash = input.password === null || input.password === undefined
          ? null
          : await hashChannelPassword(input.password);
        const visibility = input.visibility ?? 'public';
        const whitelistEnabled = input.whitelistEnabled ?? false;
        const maxMembers = input.maxMembers === undefined ? DEFAULT_MAX_MEMBERS : input.maxMembers;
        const topic = input.topic ?? '';

        try {
          await run(
            ctx.db,
            `INSERT INTO channels
               (id, server_id, name, description, visibility, password_hash, whitelist_enabled,
                max_members, status, created_by_account_id, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, ?)`,
            channelId,
            serverId,
            input.name,
            topic,
            visibility,
            passwordHash,
            whitelistEnabled ? 1 : 0,
            maxMembers,
            session.accountId,
            nowText,
            nowText,
          );
        } catch (error) {
          if (isUniqueConstraintError(error)) {
            throw new ApiError('conflict', 'A channel with this name already exists');
          }
          throw error;
        }

        await writeAuditLog(ctx, {
          actorAccountId: session.accountId,
          actor: { accountId: session.accountId, role: membership.role },
          action: 'channel.create',
          targetType: 'channel',
          targetId: channelId,
          serverId,
          channelId,
          result: 'success',
          details: {
            name: input.name,
            visibility,
            passwordRequired: passwordHash !== null,
            whitelistEnabled,
            maxMembers,
          },
        });

        const row = await selectChannelById(ctx, channelId);
        return { status: 201, body: channelToJson(row) };
      },
    });
  });

  // GET /v1/channels/{channelId} ---------------------------------------------
  router.get('/v1/channels/:channelId', async (ctx) => {
    ctx.rateLimit('channels.get', { limit: 300, windowSeconds: 60 });
    const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
    const session = await resolveSession(ctx, { required: false });
    const row = await loadChannelWithServer(ctx, channelId);
    if (!row || row.status === 'deleted' || row.server_status === 'deleted') {
      throw ApiError.notFound('Channel not found');
    }
    if (row.visibility === 'private') {
      const allowed = await canViewPrivateChannel(ctx, row, session);
      // YAML GET /v1/channels/{channelId} error codes omit `forbidden`; hide
      // private channels with 404 from callers who cannot see them.
      if (!allowed) throw ApiError.notFound('Channel not found');
    }
    return ctx.json(channelToJson(row));
  });

  // PATCH /v1/channels/{channelId} -------------------------------------------
  router.patch('/v1/channels/:channelId', async (ctx) => {
    const session = await requireSession(ctx);
    ctx.rateLimit('channels.update', { limit: 120, windowSeconds: 60, key: session.accountId });
    const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
    const existing = await loadChannelWithServer(ctx, channelId);
    if (!existing || existing.status === 'deleted') throw ApiError.notFound('Channel not found');

    // Server scope comes from the channel row, never from the client.
    const { membership } = await requireServerMember(ctx, existing.server_id, {
      session,
      roles: OWNER_OR_ADMIN,
    });

    const body = await readJsonBody(ctx.request);
    const input = parseChannelWriteBody(body, { requireName: false });
    const nowText = nowIso(ctx.now());

    if (input.name !== undefined && input.name !== existing.name) {
      const duplicate = await first(
        ctx.db,
        'SELECT id FROM channels WHERE server_id = ? AND name = ? COLLATE NOCASE AND id != ?',
        existing.server_id,
        input.name,
        channelId,
      );
      if (duplicate) throw new ApiError('conflict', 'A channel with this name already exists');
    }

    const sets = [];
    const params = [];
    if (input.name !== undefined) {
      sets.push('name = ?');
      params.push(input.name);
    }
    if (input.topic !== undefined) {
      sets.push('description = ?');
      params.push(input.topic);
    }
    if (input.visibility !== undefined) {
      sets.push('visibility = ?');
      params.push(input.visibility);
    }
    if (input.password !== undefined) {
      const hash = input.password === null ? null : await hashChannelPassword(input.password);
      sets.push('password_hash = ?');
      params.push(hash);
    }
    if (input.whitelistEnabled !== undefined) {
      sets.push('whitelist_enabled = ?');
      params.push(input.whitelistEnabled ? 1 : 0);
    }
    if (input.maxMembers !== undefined) {
      sets.push('max_members = ?');
      params.push(input.maxMembers);
    }

    const changedFields = Object.keys(input);
    if (sets.length > 0) {
      sets.push('updated_at = ?');
      params.push(nowText);
      try {
        await run(
          ctx.db,
          `UPDATE channels SET ${sets.join(', ')} WHERE id = ?`,
          ...params,
          channelId,
        );
      } catch (error) {
        if (isUniqueConstraintError(error)) {
          throw new ApiError('conflict', 'A channel with this name already exists');
        }
        throw error;
      }
      await writeAuditLog(ctx, {
        actorAccountId: session.accountId,
        actor: { accountId: session.accountId, role: membership.role },
        action: 'channel.update',
        targetType: 'channel',
        targetId: channelId,
        serverId: existing.server_id,
        channelId,
        result: 'success',
        details: { fields: changedFields },
      });
    }

    const updated = await selectChannelById(ctx, channelId);
    return ctx.json(channelToJson(updated));
  });

  // DELETE /v1/channels/{channelId} ------------------------------------------
  router.delete('/v1/channels/:channelId', async (ctx) => {
    const session = await requireSession(ctx);
    ctx.rateLimit('channels.delete', { limit: 60, windowSeconds: 60, key: session.accountId });
    const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
    const existing = await loadChannelWithServer(ctx, channelId);
    if (!existing || existing.status === 'deleted') throw ApiError.notFound('Channel not found');

    const { membership } = await requireServerMember(ctx, existing.server_id, {
      session,
      roles: OWNER_OR_ADMIN,
    });

    const nowText = nowIso(ctx.now());
    await run(
      ctx.db,
      "UPDATE channels SET status = 'deleted', deleted_at = ?, updated_at = ? WHERE id = ? AND status != 'deleted'",
      nowText,
      nowText,
      channelId,
    );
    await writeAuditLog(ctx, {
      actorAccountId: session.accountId,
      actor: { accountId: session.accountId, role: membership.role },
      action: 'channel.delete',
      targetType: 'channel',
      targetId: channelId,
      serverId: existing.server_id,
      channelId,
      result: 'success',
      details: { name: existing.name },
    });
    return ctx.empty(204);
  });

  // POST /v1/channels/{channelId}/join ---------------------------------------
  router.post('/v1/channels/:channelId/join', async (ctx) => {
    // Contract level is authenticated-or-guest, but v1 has no guest credential
    // issuance endpoint/table yet (documented gap): require a valid Session.
    const session = await requireSession(ctx);
    ctx.rateLimit('channels.join', { limit: 120, windowSeconds: 60, key: session.accountId });
    const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);

    return runIdempotent(ctx, {
      scope: 'channels.join',
      accountId: session.accountId,
      requestBody: raw,
      handler: async () => {
        const { channelPassword } = parseJoinBody(value);
        const now = ctx.now();
        const nowText = nowIso(now);

        const channel = await loadChannelWithServer(ctx, channelId);
        const auditDenied = async (reason, details = {}) => {
          await auditDeniedSafe(ctx, {
            actorAccountId: session.accountId,
            actor: { accountId: session.accountId },
            action: 'channel.join',
            targetType: 'channel_member',
            targetId: session.accountId,
            serverId: channel ? channel.server_id : null,
            channelId: channel && channel.status !== undefined ? channel.id : null,
            details: { reason, ...details },
          });
        };

        if (!channel || channel.status === 'deleted' || channel.server_status === 'deleted') {
          throw ApiError.notFound('Channel not found');
        }
        if (channel.server_status !== 'active') {
          await auditDenied('server_not_active');
          throw new ApiError('forbidden', 'Server is not active');
        }
        if (channel.status !== 'active') {
          await auditDenied('channel_not_active');
          throw new ApiError('forbidden', 'Channel is not active');
        }

        const membership = await loadMembership(ctx, channel.server_id, session.accountId);
        if (!membership || membership.status !== 'active') {
          await auditDenied('not_server_member');
          throw new ApiError('forbidden', 'You are not a member of this server');
        }
        if (isFutureIso(membership.banned_until_at, nowText)) {
          await auditDenied('banned');
          throw new ApiError('forbidden', 'You are banned from this server');
        }

        let memberRow = await findChannelMember(ctx, channelId, session.accountId);
        if (!memberRow) {
          if (channel.password_hash !== null && channel.password_hash !== undefined) {
            if (channelPassword === null) {
              await auditDenied('password_required');
              throw new ApiError('forbidden', 'Channel password is required');
            }
            const passwordOk = await verifyChannelPassword(channelPassword, channel.password_hash);
            if (!passwordOk) {
              await auditDenied('invalid_password');
              throw new ApiError('forbidden', 'Invalid channel password');
            }
          }

          if (channel.whitelist_enabled === 1) {
            const whitelisted = await first(
              ctx.db,
              'SELECT 1 AS ok FROM channel_whitelist WHERE channel_id = ? AND account_id = ?',
              channelId,
              session.accountId,
            );
            if (!whitelisted) {
              await auditDenied('not_whitelisted');
              throw new ApiError('forbidden', 'You are not on the channel whitelist');
            }
          }

          if (channel.max_members !== null && channel.max_members !== undefined) {
            const countRow = await first(
              ctx.db,
              'SELECT COUNT(*) AS c FROM channel_members WHERE channel_id = ?',
              channelId,
            );
            if (Number(countRow?.c ?? 0) >= Number(channel.max_members)) {
              await auditDenied('capacity_full', { maxMembers: Number(channel.max_members) });
              throw new ApiError('quota_exceeded', 'Channel is full', {
                details: { maxMembers: Number(channel.max_members) },
              });
            }
          }

          await run(
            ctx.db,
            `INSERT OR IGNORE INTO channel_members (server_id, channel_id, account_id, joined_at)
             VALUES (?, ?, ?, ?)`,
            channel.server_id,
            channelId,
            session.accountId,
            nowText,
          );
          memberRow = await findChannelMember(ctx, channelId, session.accountId);
          if (!memberRow) {
            // Defensive: concurrent capacity race or FK rejection.
            throw new ApiError('conflict', 'Channel membership could not be created');
          }
          await writeAuditLog(ctx, {
            actorAccountId: session.accountId,
            actor: { accountId: session.accountId, role: membership.role },
            action: 'channel.join',
            targetType: 'channel_member',
            targetId: session.accountId,
            serverId: channel.server_id,
            channelId,
            result: 'success',
            details: { role: membership.role },
          });
        }

        const muted = isFutureIso(membership.muted_until_at, nowText)
          || isFutureIso(memberRow.muted_until_at, nowText);
        const canPublish = !muted;
        return {
          status: 200,
          body: {
            channelId,
            serverId: channel.server_id,
            roomName: `srv-${channel.server_id}-chn-${channelId}`,
            joinedAt: memberRow.joined_at,
            canPublish,
            canSubscribe: true,
          },
        };
      },
    });
  });

  // GET /v1/channels/{channelId}/members -------------------------------------
  router.get('/v1/channels/:channelId/members', async (ctx) => {
    // authenticated-or-guest -> valid Session required (guest gap, see header).
    const session = await requireSession(ctx);
    ctx.rateLimit('channels.members', { limit: 120, windowSeconds: 60, key: session.accountId });
    const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
    const { limit, cursor } = parsePagination(ctx.url);

    const channel = await loadChannelWithServer(ctx, channelId);
    if (!channel || channel.status === 'deleted' || channel.server_status === 'deleted') {
      throw ApiError.notFound('Channel not found');
    }
    if (channel.visibility !== 'public') {
      const allowed = await canViewPrivateChannel(ctx, channel, session);
      if (!allowed) throw new ApiError('forbidden', 'You cannot view this channel');
    }

    const scope = `channels.members:${channelId}:${session.accountId}`;
    const where = ['cm.channel_id = ?'];
    const params = [channelId];
    if (cursor !== null) {
      const decoded = decodeCursor(scope, cursor);
      if (typeof decoded.j !== 'string' || typeof decoded.a !== 'string') {
        throw new ApiError('bad_request', 'Invalid cursor for this resource');
      }
      where.push('(cm.joined_at > ? OR (cm.joined_at = ? AND cm.account_id > ?))');
      params.push(decoded.j, decoded.j, decoded.a);
    }

    const rows = await all(
      ctx.db,
      `SELECT cm.server_id, cm.channel_id, cm.account_id, cm.joined_at,
              cm.muted_until_at AS channel_muted_until_at,
              sm.role, sm.nickname, sm.muted_until_at AS server_muted_until_at, sm.banned_until_at
         FROM channel_members cm
         JOIN server_memberships sm
           ON sm.server_id = cm.server_id AND sm.account_id = cm.account_id
        WHERE ${where.join(' AND ')}
        ORDER BY cm.joined_at ASC, cm.account_id ASC
        LIMIT ?`,
      ...params,
      limit + 1,
    );
    const { items: pageRows, hasMore } = paginate(rows, limit);
    const items = pageRows.map((row) => ({
      serverId: row.server_id,
      userId: row.account_id,
      role: row.role,
      nickname: row.nickname ?? null,
      joinedAt: row.joined_at,
      mutedUntil: pickLatestIso(row.channel_muted_until_at, row.server_muted_until_at),
      bannedUntil: row.banned_until_at ?? null,
    }));
    let nextCursor = null;
    if (hasMore && pageRows.length > 0) {
      const last = pageRows[pageRows.length - 1];
      nextCursor = encodeCursor(scope, { j: last.joined_at, a: last.account_id });
    }
    return ctx.json({ items, nextCursor, hasMore });
  });

  // GET /v1/channels/{channelId}/whitelist -----------------------------------
  router.get('/v1/channels/:channelId/whitelist', async (ctx) => {
    const session = await requireSession(ctx);
    ctx.rateLimit('channels.whitelist.get', { limit: 120, windowSeconds: 60, key: session.accountId });
    const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
    const channel = await loadChannelWithServer(ctx, channelId);
    if (!channel || channel.status === 'deleted') throw ApiError.notFound('Channel not found');
    await requireServerMember(ctx, channel.server_id, { session, roles: OWNER_OR_ADMIN });

    const rows = await all(
      ctx.db,
      'SELECT account_id FROM channel_whitelist WHERE channel_id = ? ORDER BY created_at ASC, account_id ASC',
      channelId,
    );
    return ctx.json({ channelId, userIds: rows.map((row) => row.account_id) });
  });

  // PUT /v1/channels/{channelId}/whitelist -----------------------------------
  router.put('/v1/channels/:channelId/whitelist', async (ctx) => {
    const session = await requireSession(ctx);
    ctx.rateLimit('channels.whitelist.put', { limit: 60, windowSeconds: 60, key: session.accountId });
    const channelId = assertUuid7(ctx.params.channelId, 'path.channelId');
    const channel = await loadChannelWithServer(ctx, channelId);
    if (!channel || channel.status === 'deleted') throw ApiError.notFound('Channel not found');
    const { membership } = await requireServerMember(ctx, channel.server_id, {
      session,
      roles: OWNER_OR_ADMIN,
    });

    const body = await readJsonBody(ctx.request);
    assertKnownKeys(body, 'body', ['channelId', 'userIds']);
    if (!Object.prototype.hasOwnProperty.call(body, 'channelId')) {
      throw ApiError.validation('body.channelId', 'is required');
    }
    assertUuid7(body.channelId, 'body.channelId');
    if (body.channelId !== channelId) {
      throw ApiError.validation('body.channelId', 'must match the channelId path parameter');
    }
    if (!Object.prototype.hasOwnProperty.call(body, 'userIds')) {
      throw ApiError.validation('body.userIds', 'is required');
    }
    assertArray(body.userIds, 'body.userIds', { min: 0, max: MAX_WHITELIST_ENTRIES });

    const uniqueIds = [];
    const seen = new Set();
    for (let i = 0; i < body.userIds.length; i += 1) {
      const userId = assertUuid7(body.userIds[i], `body.userIds[${i}]`);
      if (!seen.has(userId)) {
        seen.add(userId);
        uniqueIds.push(userId);
      }
    }

    if (uniqueIds.length > 0) {
      const placeholders = uniqueIds.map(() => '?').join(', ');
      const memberRows = await all(
        ctx.db,
        `SELECT account_id FROM server_memberships
          WHERE server_id = ? AND account_id IN (${placeholders})`,
        channel.server_id,
        ...uniqueIds,
      );
      const memberSet = new Set(memberRows.map((row) => row.account_id));
      const rejected = uniqueIds.filter((id) => !memberSet.has(id));
      if (rejected.length > 0) {
        throw ApiError.validation(
          'body.userIds',
          'all userIds must be members of this server',
          'Whitelist contains users that are not members of this server',
        );
      }
    }

    const nowText = nowIso(ctx.now());
    const statements = [
      ctx.db.prepare('DELETE FROM channel_whitelist WHERE channel_id = ?').bind(channelId),
    ];
    for (const userId of uniqueIds) {
      statements.push(
        ctx.db
          .prepare(
            `INSERT INTO channel_whitelist
               (server_id, channel_id, account_id, added_by_account_id, created_at)
             VALUES (?, ?, ?, ?, ?)`,
          )
          .bind(channel.server_id, channelId, userId, session.accountId, nowText),
      );
    }
    await ctx.db.batch(statements);

    await writeAuditLog(ctx, {
      actorAccountId: session.accountId,
      actor: { accountId: session.accountId, role: membership.role },
      action: 'channel.whitelist.update',
      targetType: 'channel_whitelist',
      targetId: channelId,
      serverId: channel.server_id,
      channelId,
      result: 'success',
      details: { count: uniqueIds.length },
    });

    return ctx.json({ channelId, userIds: uniqueIds });
  });
}
