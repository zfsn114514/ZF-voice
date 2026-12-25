// User profile domain routes (B-03).
//
// Contract references: docs/API_CONTRACT.md §2.8,
// docs/contracts/paths/profile.yaml, schemas/profile.json and
// requests.json#/$defs/UpdateProfileRequest.
//
// Columns come from migration 0004: accounts.avatar_url, bio, status_message,
// profile_version. Responses contain ONLY the UserProfile schema fields
// (additionalProperties: false) and never leak email, password hash, platform
// role or account status.

import { ApiError } from '../http/errors.js';
import {
  assertInteger,
  assertKnownKeys,
  assertString,
  assertUuid7,
  readJsonBody,
} from '../http/validate.js';
import { resolveSession } from '../auth/sessions.js';
import { first, nowIso } from '../db/d1.js';

const PROFILE_COLUMNS =
  'id, display_name, avatar_url, bio, status_message, profile_version, updated_at';
const PROFILE_COLUMNS_WITH_STATUS = `${PROFILE_COLUMNS}, status`;

const AVATAR_URL_RE = /^https:\/\/[^\s]+$/;
const MAX_AVATAR_URL_LENGTH = 512;

/** Maps an accounts row to the contract UserProfile shape (explicit allow-list). */
function toProfile(row) {
  return {
    userId: row.id,
    displayName: row.display_name,
    avatarUrl: row.avatar_url ?? null,
    bio: row.bio ?? '',
    statusMessage: row.status_message ?? '',
    version: row.profile_version,
    updatedAt: row.updated_at,
  };
}

function validateAvatarUrl(value) {
  if (value === null) return null;
  if (typeof value !== 'string') {
    throw ApiError.validation('body.avatarUrl', 'must be a string or null');
  }
  if (value.length < 1 || value.length > MAX_AVATAR_URL_LENGTH) {
    throw ApiError.validation('body.avatarUrl', `must be between 1 and ${MAX_AVATAR_URL_LENGTH} characters`);
  }
  if (!AVATAR_URL_RE.test(value)) {
    throw ApiError.validation('body.avatarUrl', 'must be an https URL');
  }
  return value;
}

function parseIfMatch(ctx) {
  const raw = ctx.request.headers.get('If-Match');
  if (raw === null) return null;
  const value = raw.trim();
  if (!/^[0-9]+$/.test(value)) {
    throw ApiError.validation('header.If-Match', 'must be a positive integer version');
  }
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < 1) {
    throw ApiError.validation('header.If-Match', 'must be a positive integer version');
  }
  return parsed;
}

function loadProfileRow(ctx, accountId) {
  return first(ctx.db, `SELECT ${PROFILE_COLUMNS} FROM accounts WHERE id = ?`, accountId);
}

export function registerProfileRoutes(router, deps) {
  void deps;

  // GET /v1/users/me/profile ------------------------------------------------
  router.get('/v1/users/me/profile', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('profile.read', { limit: 120, windowSeconds: 60, key: session.accountId });
    const row = await loadProfileRow(ctx, session.accountId);
    if (!row) throw ApiError.notFound('Profile not found');
    return ctx.json(toProfile(row));
  });

  // PATCH /v1/users/me/profile ----------------------------------------------
  router.patch('/v1/users/me/profile', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('profile.update', { limit: 30, windowSeconds: 60, key: session.accountId });
    const body = await readJsonBody(ctx.request);

    assertKnownKeys(body, 'body', [
      'displayName',
      'avatarUrl',
      'bio',
      'statusMessage',
      'expectedVersion',
    ]);
    if (body.expectedVersion === undefined) {
      throw ApiError.validation('body.expectedVersion', 'is required');
    }
    const expectedVersion = assertInteger(body.expectedVersion, 'body.expectedVersion', { min: 1 });

    let displayName;
    if (body.displayName !== undefined) {
      displayName = assertString(body.displayName, 'body.displayName', { min: 1, max: 64 });
    }
    let avatarUrl;
    if (body.avatarUrl !== undefined) {
      avatarUrl = validateAvatarUrl(body.avatarUrl);
    }
    let bio;
    if (body.bio !== undefined) {
      if (typeof body.bio !== 'string') throw ApiError.validation('body.bio', 'must be a string');
      if (body.bio.length > 280) throw ApiError.validation('body.bio', 'must be at most 280 characters');
      bio = body.bio;
    }
    let statusMessage;
    if (body.statusMessage !== undefined) {
      if (typeof body.statusMessage !== 'string') {
        throw ApiError.validation('body.statusMessage', 'must be a string');
      }
      if (body.statusMessage.length > 120) {
        throw ApiError.validation('body.statusMessage', 'must be at most 120 characters');
      }
      statusMessage = body.statusMessage;
    }

    const ifMatch = parseIfMatch(ctx);

    const current = await first(
      ctx.db,
      `SELECT ${PROFILE_COLUMNS_WITH_STATUS} FROM accounts WHERE id = ?`,
      session.accountId,
    );
    if (!current) throw ApiError.notFound('Profile not found');

    if (expectedVersion !== current.profile_version) {
      throw new ApiError('precondition_failed', 'Profile version mismatch', {
        details: { currentVersion: current.profile_version },
      });
    }
    if (ifMatch !== null && ifMatch !== current.profile_version) {
      throw new ApiError('precondition_failed', 'If-Match version mismatch', {
        details: { currentVersion: current.profile_version },
      });
    }

    const sets = [];
    const params = [];
    if (displayName !== undefined) {
      sets.push('display_name = ?');
      params.push(displayName);
    }
    if (avatarUrl !== undefined) {
      sets.push('avatar_url = ?');
      params.push(avatarUrl);
    }
    if (bio !== undefined) {
      sets.push('bio = ?');
      params.push(bio);
    }
    if (statusMessage !== undefined) {
      sets.push('status_message = ?');
      params.push(statusMessage);
    }
    const nowText = nowIso(ctx.now());
    sets.push('updated_at = ?');
    params.push(nowText);
    sets.push('profile_version = profile_version + 1');

    // Optimistic concurrency at the SQL level: the update only applies when the
    // stored version still equals expectedVersion, and the fresh row is read in
    // the same batch/transaction.
    const results = await ctx.db.batch([
      ctx.db
        .prepare(
          `UPDATE accounts SET ${sets.join(', ')} WHERE id = ? AND profile_version = ?`,
        )
        .bind(...params, session.accountId, expectedVersion),
      ctx.db
        .prepare(`SELECT ${PROFILE_COLUMNS} FROM accounts WHERE id = ?`)
        .bind(session.accountId),
    ]);
    const changes = results?.[0]?.meta?.changes ?? 0;
    if (changes === 0) {
      throw new ApiError('precondition_failed', 'Profile version mismatch', {
        details: { currentVersion: current.profile_version },
      });
    }
    const updated = results?.[1]?.results?.[0];
    if (!updated) throw ApiError.notFound('Profile not found');
    return ctx.json(toProfile(updated));
  });

  // GET /v1/users/{userId}/profile ------------------------------------------
  router.get('/v1/users/:userId/profile', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('profile.public', { limit: 120, windowSeconds: 60, key: session.accountId });
    const userId = assertUuid7(ctx.params.userId, 'path.userId');

    const row = await first(
      ctx.db,
      `SELECT ${PROFILE_COLUMNS_WITH_STATUS} FROM accounts WHERE id = ?`,
      userId,
    );
    if (!row || row.status === 'deleted') throw ApiError.notFound('Profile not found');
    if (row.status !== 'active') throw ApiError.forbidden('Profile is not available');
    return ctx.json(toProfile(row));
  });
}
