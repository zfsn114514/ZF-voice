// Session, server-role, host-token and enrollment-token authentication helpers.
//
// Security rules (contract §1.9):
//   - Only SHA-256 hashes of opaque tokens are stored in D1.
//   - Roles are always resolved from server_memberships for the specific
//     server; clients can never elevate themselves by sending a role or a
//     different serverId.
//   - Platform operator role is separate from server owner/admin/member roles.

import { ApiError } from '../http/errors.js';
import { bearerToken, randomToken, requireBearer, sha256Hex, uuidv7 } from './tokens.js';
import { first, nowIso, run } from '../db/d1.js';

export const ROLE_RANK = Object.freeze({ owner: 4, admin: 3, member: 2, guest: 1 });
export const OWNER_OR_ADMIN = Object.freeze(['owner', 'admin']);
export const SERVER_MEMBER_ROLES = Object.freeze(['owner', 'admin', 'member']);

/**
 * Resolves the caller's session from `Authorization: Bearer <token>`.
 * Returns null when `required` is false and no header is present.
 * Throws `unauthorized` for missing/invalid/revoked tokens and `expired` for
 * timed-out sessions.
 */
export async function resolveSession(ctx, { required = true } = {}) {
  const token = bearerToken(ctx.request);
  if (token === null) {
    if (required) throw new ApiError('unauthorized', 'Authentication required');
    return null;
  }
  const tokenHash = await sha256Hex(token);
  const row = await first(
    ctx.db,
    `SELECT s.id AS session_id, s.account_id, s.expires_at, s.revoked_at,
            a.status AS account_status, a.platform_role, a.username, a.display_name
       FROM sessions s
       JOIN accounts a ON a.id = s.account_id
      WHERE s.token_hash = ?`,
    tokenHash,
  );
  if (!row) throw new ApiError('unauthorized', 'Invalid session token');
  if (row.revoked_at !== null) throw new ApiError('unauthorized', 'Session has been revoked');
  if (row.expires_at <= nowIso(ctx.now())) throw new ApiError('expired', 'Session has expired');
  if (row.account_status !== 'active') throw new ApiError('forbidden', 'Account is not active');
  return {
    sessionId: row.session_id,
    accountId: row.account_id,
    platformRole: row.platform_role,
    username: row.username,
    displayName: row.display_name,
    expiresAt: row.expires_at,
  };
}

export async function requireSession(ctx) {
  const session = await resolveSession(ctx, { required: true });
  return session;
}

/** Creates a session row and returns the plaintext token once (never stored). */
export async function createSessionRecord(ctx, accountId, { rememberMe = false, ttlSeconds } = {}) {
  const now = ctx.now();
  const createdAt = nowIso(now);
  const ttl = ttlSeconds ?? (rememberMe ? 30 * 86_400 : 86_400);
  const expiresAt = new Date(now.getTime() + ttl * 1000).toISOString();
  const sessionId = uuidv7(now.getTime());
  const token = randomToken();
  const tokenHash = await sha256Hex(token);
  await run(
    ctx.db,
    `INSERT INTO sessions (id, account_id, token_hash, remember_me, created_at, expires_at)
     VALUES (?, ?, ?, ?, ?, ?)`,
    sessionId,
    accountId,
    tokenHash,
    rememberMe ? 1 : 0,
    createdAt,
    expiresAt,
  );
  return { sessionId, token, expiresAt };
}

export async function loadServer(ctx, serverId) {
  const server = await first(ctx.db, 'SELECT * FROM servers WHERE id = ?', serverId);
  if (!server || server.status === 'deleted') throw ApiError.notFound('Server not found');
  return server;
}

export async function loadMembership(ctx, serverId, accountId) {
  return first(
    ctx.db,
    `SELECT id, server_id, account_id, role, status, nickname, muted_until_at, banned_until_at, created_at, updated_at
       FROM server_memberships
      WHERE server_id = ? AND account_id = ?`,
    serverId,
    accountId,
  );
}

export function assertMembershipUsable(membership, nowText) {
  if (!membership) throw new ApiError('forbidden', 'You are not a member of this server');
  if (membership.status !== 'active') throw new ApiError('forbidden', 'Your membership is not active');
  if (membership.banned_until_at && membership.banned_until_at > nowText) {
    throw new ApiError('forbidden', 'You are banned from this server');
  }
  return membership;
}

/**
 * Requires an authenticated user who is an active member of `serverId` (and,
 * when `roles` is provided, holds one of those server-scoped roles).
 */
export async function requireServerMember(ctx, serverId, { session, roles } = {}) {
  const auth = session ?? (await resolveSession(ctx));
  const server = await loadServer(ctx, serverId);
  if (server.status !== 'active') throw new ApiError('forbidden', 'Server is not active');
  const membership = assertMembershipUsable(
    await loadMembership(ctx, serverId, auth.accountId),
    nowIso(ctx.now()),
  );
  if (roles && !roles.includes(membership.role)) {
    throw new ApiError('forbidden', 'Insufficient server role');
  }
  return { auth, server, membership };
}

/**
 * Requires a host token bound to `serverId` (contract §1.9 `host` level).
 * Tokens are matched by hash inside the host_tokens table for that server.
 */
export async function requireHostToken(ctx, serverId) {
  const token = requireBearer(ctx.request);
  const tokenHash = await sha256Hex(token);
  const nowText = nowIso(ctx.now());
  const row = await first(
    ctx.db,
    `SELECT id, server_id, status, expires_at
       FROM host_tokens
      WHERE server_id = ? AND token_hash = ?`,
    serverId,
    tokenHash,
  );
  if (!row || row.status !== 'active') throw new ApiError('unauthorized', 'Invalid host token');
  if (row.expires_at !== null && row.expires_at <= nowText) {
    throw new ApiError('expired', 'Host token has expired');
  }
  const server = await first(ctx.db, 'SELECT id, owner_account_id, status FROM servers WHERE id = ?', serverId);
  if (!server || server.status === 'deleted') throw new ApiError('not_found', 'Server not found');
  if (server.status !== 'active') throw new ApiError('forbidden', 'Server is suspended');
  return { server, tokenHash, tokenId: row.id };
}

/**
 * Requires a one-time enrollment token. Consumption must be performed by the
 * caller with an atomic `UPDATE ... WHERE consumed_at IS NULL` guarded update.
 */
export async function requireEnrollmentToken(ctx) {
  const token = requireBearer(ctx.request);
  const tokenHash = await sha256Hex(token);
  const nowText = nowIso(ctx.now());
  const row = await first(
    ctx.db,
    `SELECT token_hash, server_id, created_at, expires_at, consumed_at
       FROM server_enrollment_tokens
      WHERE token_hash = ?`,
    tokenHash,
  );
  if (!row) throw new ApiError('unauthorized', 'Invalid enrollment token');
  if (row.consumed_at !== null) throw new ApiError('conflict', 'Enrollment token has already been used');
  if (row.expires_at <= nowText) throw new ApiError('expired', 'Enrollment token has expired');
  return row;
}

/** Creates a host token row (hash only) and returns the plaintext token once. */
export async function issueHostToken(ctx, serverId, { expiresAt = null, rotatedAt = null } = {}) {
  const token = randomToken();
  const tokenHash = await sha256Hex(token);
  const id = uuidv7(ctx.now().getTime());
  const nowText = nowIso(ctx.now());
  await run(
    ctx.db,
    `INSERT INTO host_tokens (id, server_id, token_hash, status, created_at, expires_at, rotated_at)
     VALUES (?, ?, ?, 'active', ?, ?, ?)`,
    id,
    serverId,
    tokenHash,
    nowText,
    expiresAt,
    rotatedAt,
  );
  return { id, token, tokenHash };
}

/** Creates a one-time enrollment token bound to `serverId` and returns it once. */
export async function issueEnrollmentToken(ctx, serverId, { ttlSeconds = 3600 } = {}) {
  const token = randomToken();
  const tokenHash = await sha256Hex(token);
  const now = ctx.now();
  const createdAt = nowIso(now);
  const expiresAt = new Date(now.getTime() + ttlSeconds * 1000).toISOString();
  await run(
    ctx.db,
    `INSERT INTO server_enrollment_tokens (token_hash, server_id, created_at, expires_at)
     VALUES (?, ?, ?, ?)`,
    tokenHash,
    serverId,
    createdAt,
    expiresAt,
  );
  return { token, tokenHash, expiresAt };
}
