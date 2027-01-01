// Account, session and password domain routes (B-03).
//
// Contract references: docs/API_CONTRACT.md §1.8, §1.9, §2.1 and
// docs/contracts/paths/account.yaml; schemas auth/user/session/page/error and
// requests.json (RegisterRequest, LoginRequest, ChangePasswordRequest).
//
// Security notes:
//   - Passwords are hashed with PBKDF2-HMAC-SHA256 (100,000 iterations, 16-byte
//     salt, 32-byte output) stored as
//     `pbkdf2-sha256$100000$<saltB64url>$<hashB64url>` and verified with a
//     constant-time byte comparison. Plaintext passwords never leave memory and
//     are never written to responses, audit logs or the database.
//   - Legacy accounts migrated from `voice_users` may still hold a
//     `pbkdf2-sha512$<iter>$<saltHex>$<hashHex>` hash (iter 1..100000, salt fed
//     to PBKDF2 as ASCII hex text). It is verified only by an exact regex and
//     upgraded transparently to pbkdf2-sha256 on the next successful login.
//   - Session tokens are opaque random values; only their SHA-256 hash is stored
//     in `sessions.token_hash`.
//   - Login failures never distinguish unknown user vs. wrong password.

import { ApiError } from '../http/errors.js';
import {
  LIMITS,
  assertKnownKeys,
  assertString,
  assertUuid7,
  parsePagination,
  readJsonBody,
  readJsonBodyWithRaw,
  requireIdempotencyKey,
} from '../http/validate.js';
import { base64UrlDecode, base64UrlEncode, randomToken, sha256Hex, uuidv7 } from '../auth/tokens.js';
import { createSessionRecord, resolveSession } from '../auth/sessions.js';
import { readTrustSecret, signInteropToken, verifyInteropToken } from '../auth/interop_jwt.js';
import {
  addSecondsIso,
  all,
  decodeCursor,
  encodeCursor,
  first,
  isUniqueConstraintError,
  nowIso,
  run,
} from '../db/d1.js';
import { writeAuditLog } from '../audit.js';
import { runIdempotent } from '../middleware/idempotency.js';

// ---------------------------------------------------------------------------
// Password hashing (Web Crypto PBKDF2-SHA256)
// ---------------------------------------------------------------------------

const PBKDF2_PREFIX = 'pbkdf2-sha256';
const PBKDF2_ITERATIONS = 100_000;
const PBKDF2_SALT_BYTES = 16;
const PBKDF2_KEY_BYTES = 32;
const PASSWORD_HASH_RE = /^pbkdf2-sha256\$([0-9]{1,7})\$([A-Za-z0-9_-]{16,64})\$([A-Za-z0-9_-]{32,128})$/;
const MAX_PBKDF2_ITERATIONS = 1_000_000;
// Legacy records migrated from the old `voice_users.password_rec` use
// PBKDF2-HMAC-SHA512 with the salt stored as 32 lowercase hex characters that
// were fed to PBKDF2 as ASCII/UTF-8 text (not hex-decoded). Only iterations
// 1..100000 are accepted: Workers' PBKDF2 cap, and records that needed more
// (e.g. 120000 / missing iter) are migrated with password_hash = NULL.
const LEGACY_PBKDF2_PREFIX = 'pbkdf2-sha512';
const LEGACY_PBKDF2_MAX_ITERATIONS = 100_000;
const LEGACY_PBKDF2_KEY_BITS = 512;
const LEGACY_PASSWORD_HASH_RE = /^pbkdf2-sha512\$(0|[1-9][0-9]{0,6})\$([0-9a-f]{32})\$([0-9a-f]{128})$/;
// Fixed salt used only to burn comparable CPU time when an account is missing.
const DUMMY_SALT = new Uint8Array(PBKDF2_SALT_BYTES);

const textEncoder = new TextEncoder();

async function derivePasswordBits(password, salt, iterations) {
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    textEncoder.encode(password),
    'PBKDF2',
    false,
    ['deriveBits'],
  );
  const bits = await crypto.subtle.deriveBits(
    { name: 'PBKDF2', salt, iterations, hash: 'SHA-256' },
    keyMaterial,
    PBKDF2_KEY_BYTES * 8,
  );
  return new Uint8Array(bits);
}

async function deriveLegacyPasswordBits(password, saltHex, iterations) {
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    textEncoder.encode(password),
    'PBKDF2',
    false,
    ['deriveBits'],
  );
  const bits = await crypto.subtle.deriveBits(
    { name: 'PBKDF2', salt: textEncoder.encode(saltHex), iterations, hash: 'SHA-512' },
    keyMaterial,
    LEGACY_PBKDF2_KEY_BITS,
  );
  return new Uint8Array(bits);
}

function hexToBytes(hex) {
  const bytes = new Uint8Array(hex.length / 2);
  for (let i = 0; i < bytes.length; i += 1) {
    bytes[i] = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
  }
  return bytes;
}

/** True only for strictly formatted, verifiable legacy PBKDF2-SHA512 hashes. */
export function isLegacyPasswordHash(storedHash) {
  if (typeof storedHash !== 'string') return false;
  const match = LEGACY_PASSWORD_HASH_RE.exec(storedHash);
  if (!match) return false;
  const iterations = Number(match[1]);
  return (
    Number.isSafeInteger(iterations) &&
    iterations >= 1 &&
    iterations <= LEGACY_PBKDF2_MAX_ITERATIONS
  );
}

/** Hashes a plaintext password into the stored pbkdf2-sha256 format (<= 255 chars). */
export async function hashPassword(password) {
  const salt = crypto.getRandomValues(new Uint8Array(PBKDF2_SALT_BYTES));
  const derived = await derivePasswordBits(password, salt, PBKDF2_ITERATIONS);
  return `${PBKDF2_PREFIX}$${PBKDF2_ITERATIONS}$${base64UrlEncode(salt)}$${base64UrlEncode(derived)}`;
}

function constantTimeEqual(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a[i] ^ b[i];
  return diff === 0;
}

async function verifyLegacyPassword(password, storedHash) {
  const match = LEGACY_PASSWORD_HASH_RE.exec(storedHash);
  if (!match) return false;
  const iterations = Number(match[1]);
  if (
    !Number.isSafeInteger(iterations) ||
    iterations < 1 ||
    iterations > LEGACY_PBKDF2_MAX_ITERATIONS
  ) {
    return false;
  }
  const expected = hexToBytes(match[3]);
  if (expected.length !== LEGACY_PBKDF2_KEY_BITS / 8) return false;
  let derived;
  try {
    derived = await deriveLegacyPasswordBits(password, match[2], iterations);
  } catch {
    return false;
  }
  return constantTimeEqual(derived, expected);
}

/** Verifies a password against a stored hash. Unknown formats fail closed. */
export async function verifyPassword(password, storedHash) {
  if (typeof storedHash !== 'string') return false;
  if (storedHash.startsWith(`${LEGACY_PBKDF2_PREFIX}$`)) {
    return verifyLegacyPassword(password, storedHash);
  }
  const match = PASSWORD_HASH_RE.exec(storedHash);
  if (!match) return false;
  const iterations = Number(match[1]);
  if (!Number.isSafeInteger(iterations) || iterations < 1 || iterations > MAX_PBKDF2_ITERATIONS) {
    return false;
  }
  let salt;
  let expected;
  try {
    salt = base64UrlDecode(match[2]);
    expected = base64UrlDecode(match[3]);
  } catch {
    return false;
  }
  if (salt.length !== PBKDF2_SALT_BYTES || expected.length !== PBKDF2_KEY_BYTES) return false;
  const derived = await derivePasswordBits(password, salt, iterations);
  return constantTimeEqual(derived, expected);
}

/**
 * Transparently re-hashes a verified legacy PBKDF2-SHA512 password into the
 * current PBKDF2-SHA256 format. Best-effort: any failure is logged without
 * secrets and never fails the already-verified login. The conditional UPDATE
 * on the old hash keeps a concurrent password change from being overwritten.
 */
async function upgradeLegacyPasswordIfNeeded(ctx, account, password, nowText) {
  if (!isLegacyPasswordHash(account.password_hash)) return;
  try {
    const upgradedHash = await hashPassword(password);
    await run(
      ctx.db,
      'UPDATE accounts SET password_hash = ?, updated_at = ? WHERE id = ? AND password_hash = ?',
      upgradedHash,
      nowText,
      account.id,
      account.password_hash,
    );
  } catch (error) {
    console.error(
      JSON.stringify({
        level: 'error',
        event: 'legacy_password_upgrade_failed',
        requestId: ctx.requestId ?? null,
        accountId: account.id,
        name: error?.name ?? 'Error',
      }),
    );
  }
}

async function burnPasswordTime(password) {
  try {
    await derivePasswordBits(password, DUMMY_SALT, PBKDF2_ITERATIONS);
  } catch {
    // timing equalisation is best-effort only
  }
}

// ---------------------------------------------------------------------------
// Row -> JSON mapping (explicit, camelCase, schema allow-lists only)
// ---------------------------------------------------------------------------

const ACCOUNT_COLUMNS =
  'id, username, display_name, avatar_url, password_hash, status, platform_role, token_epoch, is_guest, created_at, updated_at';

function toUser(row) {
  return {
    userId: row.id,
    username: row.username,
    displayName: row.display_name,
    // 客户端 AuthUser.isGuest 依赖 role 字段：guest 账号 platform_role 是
    // 'user' 但 is_guest=1，必须按 is_guest 归一，否则客户端永远认不出游客。
    role: row.is_guest === 1 || row.is_guest === true
        ? 'guest'
        : (row.platform_role || 'user'),
    avatarUrl: row.avatar_url ?? null,
    accountStatus: row.status,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

/**
 * 签发互信 JWT；密钥未配置（本地开发）时返回 null，不阻断旧 opaque session 兼容路径。
 */
async function issueInteropTokenOrNull(ctx, row, role) {
  try {
    const secret = readTrustSecret(ctx.env);
    const { token } = await signInteropToken({
      subject: row.id,
      role,
      name: row.display_name,
      epoch: row.token_epoch ?? 0,
      secret,
    });
    return token;
  } catch (error) {
    if (error instanceof ApiError && error.code === 'service_unavailable') return null;
    throw error;
  }
}

function toSession(row) {
  return {
    sessionId: row.id,
    userId: row.account_id,
    deviceLabel: null,
    createdAt: row.created_at,
    lastSeenAt: row.last_seen_at ?? row.created_at,
    expiresAt: row.expires_at,
    revokedAt: row.revoked_at ?? null,
  };
}

function buildAuthBody(userRow, sessionRow, sessionToken, interopToken = null) {
  return { user: toUser(userRow), session: toSession(sessionRow), sessionToken, token: interopToken };
}

function loadAccountRow(ctx, accountId) {
  return first(ctx.db, `SELECT ${ACCOUNT_COLUMNS} FROM accounts WHERE id = ?`, accountId);
}

// ---------------------------------------------------------------------------
// Idempotency helpers
// ---------------------------------------------------------------------------

const IDEMPOTENCY_CONFLICT_MESSAGE =
  'Idempotency-Key was reused with a different request payload or principal';

/**
 * Rejects an Idempotency-Key that is already bound to a different account for
 * the same scope (the shared runIdempotent store keys on scope+account+key, so
 * cross-principal reuse is checked explicitly here).
 */
async function assertNoForeignIdempotencyKey(ctx, scope, key, accountId, nowText) {
  const row = await first(
    ctx.db,
    `SELECT account_id FROM idempotency_keys
      WHERE scope = ? AND key = ? AND account_id <> ? AND expires_at > ?
      LIMIT 1`,
    scope,
    key,
    accountId,
    nowText,
  );
  if (row) throw new ApiError('idempotency_conflict', IDEMPOTENCY_CONFLICT_MESSAGE);
}

function registerRequestHash(ctx, rawBody) {
  return sha256Hex(`${ctx.method} ${ctx.url.pathname}\n${rawBody ?? ''}`);
}

/**
 * Looks up an existing register idempotency record by (scope, key) across all
 * accounts (registration happens before an account id exists). Returns the
 * stored row when the payload hash matches; throws idempotency_conflict when
 * the key was used with a different payload.
 */
async function findRegisterIdempotency(ctx, key, requestHash, nowText) {
  const rows = await all(
    ctx.db,
    `SELECT account_id, request_hash, response_status, response_body_json, expires_at
       FROM idempotency_keys
      WHERE scope = ? AND key = ?
      ORDER BY created_at ASC`,
    'auth.register',
    key,
  );
  const active = rows.filter((row) => row.expires_at > nowText);
  if (active.length > 0) {
    if (active.some((row) => row.request_hash !== requestHash)) {
      throw new ApiError('idempotency_conflict', IDEMPOTENCY_CONFLICT_MESSAGE);
    }
    return active[0];
  }
  if (rows.length > 0) {
    await run(
      ctx.db,
      `DELETE FROM idempotency_keys WHERE scope = ? AND key = ? AND expires_at <= ?`,
      'auth.register',
      key,
      nowText,
    );
  }
  return null;
}

function replayStored(ctx, row) {
  const body = row.response_body_json ? JSON.parse(row.response_body_json) : null;
  return ctx.json(body, {
    status: row.response_status,
    headers: { 'Idempotency-Replayed': 'true' },
  });
}

// ---------------------------------------------------------------------------
// Route registration
// ---------------------------------------------------------------------------

export function registerAccountRoutes(router, deps) {
  void deps;

  // POST /v1/auth/register ---------------------------------------------------
  router.post('/v1/auth/register', async (ctx) => {
    ctx.rateLimit('auth.register', { limit: 10, windowSeconds: 60, key: ctx.clientKey() });
    const key = requireIdempotencyKey(ctx.request);
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);

    assertKnownKeys(value, 'body', ['username', 'displayName', 'password', 'invitationCode']);
    const username = assertString(value.username, 'body.username', {
      min: 3,
      max: 32,
      pattern: /^[a-zA-Z0-9_-]{3,32}$/,
    });
    const displayName = assertString(value.displayName, 'body.displayName', { min: 1, max: 64 });
    const password = assertString(value.password, 'body.password', { min: 12, max: 256 });
    if (value.invitationCode !== undefined && value.invitationCode !== null) {
      assertString(value.invitationCode, 'body.invitationCode', { min: 0, max: 64 });
    }

    const now = ctx.now();
    const nowText = nowIso(now);
    const requestHash = await registerRequestHash(ctx, raw);

    // No account exists yet: look up the key by scope + key only.
    const existing = await findRegisterIdempotency(ctx, key, requestHash, nowText);
    if (existing) return replayStored(ctx, existing);

    const passwordHash = await hashPassword(password);
    const accountId = uuidv7(now.getTime());
    const sessionId = uuidv7(now.getTime());
    const token = randomToken();
    const tokenHash = await sha256Hex(token);
    const expiresAt = addSecondsIso(now, 86_400);
    const idempotencyExpiresAt = addSecondsIso(now, LIMITS.idempotencyTtlSeconds);

    const userRow = {
      id: accountId,
      username,
      display_name: displayName,
      avatar_url: null,
      status: 'active',
      token_epoch: 0,
      created_at: nowText,
      updated_at: nowText,
    };
    const sessionRow = {
      id: sessionId,
      account_id: accountId,
      created_at: nowText,
      last_seen_at: nowText,
      expires_at: expiresAt,
      revoked_at: null,
    };
    const interopToken = await issueInteropTokenOrNull(ctx, userRow, 'user');
    const body = buildAuthBody(userRow, sessionRow, token, interopToken);
    const bodyJson = JSON.stringify(body);

    try {
      await ctx.db.batch([
        ctx.db
          .prepare(
            `INSERT INTO accounts
               (id, username, email, display_name, avatar_url, avatar_storage_key, password_hash,
                status, platform_role, token_epoch, is_guest, pushed_to_site, created_at, updated_at, bio, status_message, profile_version)
             VALUES (?, ?, NULL, ?, NULL, NULL, ?, 'active', 'user', 0, 0, 0, ?, ?, '', '', 1)`,
          )
          .bind(accountId, username, displayName, passwordHash, nowText, nowText),
        ctx.db
          .prepare(
            `INSERT INTO sessions
               (id, account_id, token_hash, remember_me, created_at, expires_at, last_seen_at)
             VALUES (?, ?, ?, 0, ?, ?, ?)`,
          )
          .bind(sessionId, accountId, tokenHash, nowText, expiresAt, nowText),
        ctx.db
          .prepare(
            `INSERT INTO idempotency_keys
               (scope, account_id, key, request_hash, response_status, response_body_json, created_at, expires_at)
             VALUES ('auth.register', ?, ?, ?, 201, ?, ?, ?)`,
          )
          .bind(accountId, key, requestHash, bodyJson, nowText, idempotencyExpiresAt),
      ]);
    } catch (error) {
      if (isUniqueConstraintError(error)) {
        // A concurrent identical request may have won the race and committed
        // its idempotency record together with the account; converge on it.
        const winner = await findRegisterIdempotency(ctx, key, requestHash, nowText);
        if (winner) return replayStored(ctx, winner);
        throw new ApiError('conflict', 'Username is already registered');
      }
      throw error;
    }

    await writeAuditLog(ctx, {
      actorAccountId: accountId,
      actor: { accountId },
      action: 'auth.register',
      targetType: 'account',
      targetId: accountId,
      result: 'success',
    });

    return ctx.json(body, { status: 201 });
  });

  // POST /v1/auth/login ------------------------------------------------------
  router.post('/v1/auth/login', async (ctx) => {
    ctx.rateLimit('auth.login', { limit: 10, windowSeconds: 60, key: ctx.clientKey() });
    const key = requireIdempotencyKey(ctx.request);
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);

    assertKnownKeys(value, 'body', ['username', 'password']);
    const username = assertString(value.username, 'body.username', { min: 1, max: 64 });
    const password = assertString(value.password, 'body.password', { min: 1, max: 256 });

    const nowText = nowIso(ctx.now());
    const account = await first(
      ctx.db,
      `SELECT ${ACCOUNT_COLUMNS} FROM accounts WHERE username = ?`,
      username,
    );

    const passwordOk = account
      ? await verifyPassword(password, account.password_hash)
      : (await burnPasswordTime(password), false);

    if (!account || !passwordOk) {
      await writeAuditLog(ctx, {
        actorAccountId: null,
        actor: { type: 'anonymous' },
        action: 'auth.login',
        targetType: 'account',
        targetId: account?.id ?? 'unknown',
        result: 'denied',
        details: { reason: 'invalid_credentials' },
      });
      throw new ApiError('unauthorized', 'Invalid username or password');
    }

    if (account.status === 'suspended') {
      await writeAuditLog(ctx, {
        actorAccountId: account.id,
        actor: { accountId: account.id },
        action: 'auth.login',
        targetType: 'account',
        targetId: account.id,
        result: 'denied',
        details: { reason: 'account_suspended' },
      });
      throw new ApiError('forbidden', 'Account is suspended');
    }

    if (account.status !== 'active') {
      await writeAuditLog(ctx, {
        actorAccountId: null,
        actor: { type: 'anonymous' },
        action: 'auth.login',
        targetType: 'account',
        targetId: account.id,
        result: 'denied',
        details: { reason: 'account_inactive' },
      });
      throw new ApiError('unauthorized', 'Invalid username or password');
    }

    await assertNoForeignIdempotencyKey(ctx, 'auth.login', key, account.id, nowText);

    return runIdempotent(ctx, {
      scope: 'auth.login',
      accountId: account.id,
      requestBody: raw,
      handler: async (c) => {
        const now = c.now();
        const createdAt = nowIso(now);
        const frozenCtx = { ...c, now: () => now };
        await upgradeLegacyPasswordIfNeeded(c, account, password, createdAt);
        const created = await createSessionRecord(frozenCtx, account.id, { ttlSeconds: 86_400 });
        await run(c.db, 'UPDATE sessions SET last_seen_at = ? WHERE id = ?', createdAt, created.sessionId);

        const userRow = await loadAccountRow(c, account.id);
        if (!userRow) throw new ApiError('unauthorized', 'Invalid username or password');

        await writeAuditLog(c, {
          actorAccountId: account.id,
          actor: { accountId: account.id },
          action: 'auth.login',
          targetType: 'session',
          targetId: created.sessionId,
          result: 'success',
        });

        const sessionRow = {
          id: created.sessionId,
          account_id: account.id,
          created_at: createdAt,
          last_seen_at: createdAt,
          expires_at: created.expiresAt,
          revoked_at: null,
        };
        const interopToken = await issueInteropTokenOrNull(c, userRow, 'user');
        return {
          status: 200,
          body: buildAuthBody(userRow, sessionRow, created.token, interopToken),
        };
      },
    });
  });

  // POST /v1/auth/guest ------------------------------------------------------
  router.post('/v1/auth/guest', async (ctx) => {
    ctx.rateLimit('auth.guest', { limit: 20, windowSeconds: 60, key: ctx.clientKey() });
    const now = ctx.now();
    const nowText = nowIso(now);
    const accountId = uuidv7(now.getTime());
    const suffix = accountId.replace(/-/g, '').slice(0, 10);
    const username = `guest-${suffix}`;
    const displayName = `访客${accountId.slice(-6)}`;

    await ctx.db.batch([
      ctx.db
        .prepare(
          `INSERT INTO accounts
             (id, username, email, display_name, avatar_url, avatar_storage_key, password_hash,
              status, platform_role, token_epoch, is_guest, pushed_to_site, created_at, updated_at, bio, status_message, profile_version)
           VALUES (?, ?, NULL, ?, NULL, NULL, NULL, 'active', 'user', 0, 1, 0, ?, ?, '', '', 1)`,
        )
        .bind(accountId, username, displayName, nowText, nowText),
    ]);

    const userRow = await loadAccountRow(ctx, accountId);
    if (!userRow) throw new ApiError('service_unavailable', 'Guest account could not be created');
    const interopToken = await issueInteropTokenOrNull(ctx, userRow, 'guest');

    await writeAuditLog(ctx, {
      actorAccountId: accountId,
      actor: { accountId },
      action: 'auth.guest',
      targetType: 'account',
      targetId: accountId,
      result: 'success',
    });

    return ctx.json({ token: interopToken, user: toUser(userRow) }, { status: 201 });
  });

  // POST /v1/auth/logout -----------------------------------------------------
  router.post('/v1/auth/logout', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.logout', { limit: 60, windowSeconds: 60, key: session.accountId });
    const nowText = nowIso(ctx.now());
    await run(
      ctx.db,
      `UPDATE sessions SET revoked_at = ?, revoked_reason = 'logout'
        WHERE id = ? AND revoked_at IS NULL`,
      nowText,
      session.sessionId,
    );
    await writeAuditLog(ctx, {
      actorAccountId: session.accountId,
      actor: { accountId: session.accountId },
      action: 'auth.logout',
      targetType: 'session',
      targetId: session.sessionId,
      result: 'success',
    });
    return ctx.empty(204);
  });

  // GET /v1/auth/me ----------------------------------------------------------
  // 优先按互信 JWT（Bearer）本地验签 + ep 比对；失败回退旧 opaque session，兼容既有客户端。
  router.get('/v1/auth/me', async (ctx) => {
    const authorization = ctx.request.headers.get('Authorization') ?? '';
    const bearer = authorization.startsWith('Bearer ') ? authorization.slice(7).trim() : '';

    if (bearer) {
      let interopHandled = false;
      try {
        const secret = readTrustSecret(ctx.env);
        const payload = await verifyInteropToken(bearer, secret, { now: ctx.now() });
        const row = await first(ctx.db, `SELECT ${ACCOUNT_COLUMNS} FROM accounts WHERE id = ?`, payload.sub);
        if (!row) throw new ApiError('unauthorized', 'Account not found');
        if (Number(payload.ep ?? 0) !== Number(row.token_epoch ?? 0)) {
          throw new ApiError('unauthorized', 'Token epoch mismatch');
        }
        ctx.rateLimit('auth.me', { limit: 120, windowSeconds: 60, key: row.id });
        return ctx.json(toUser(row));
      } catch (error) {
        const serviceUnavailable =
          error instanceof ApiError && error.code === 'service_unavailable';
        if (serviceUnavailable) {
          interopHandled = false; // 密钥未配置：落到旧 session 路径
        } else if (error instanceof ApiError && error.code === 'unauthorized') {
          interopHandled = true; // JWT 明确无效：不再回退旧 session
        } else {
          throw error;
        }
      }
      if (interopHandled) throw new ApiError('unauthorized', 'Invalid or expired token');
    }

    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.me', { limit: 120, windowSeconds: 60, key: session.accountId });
    const row = await loadAccountRow(ctx, session.accountId);
    if (!row) throw new ApiError('unauthorized', 'Account not found');
    return ctx.json(toUser(row));
  });

  // POST /v1/auth/sessions/refresh ------------------------------------------
  router.post('/v1/auth/sessions/refresh', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.refresh', { limit: 30, windowSeconds: 60, key: session.accountId });
    const key = requireIdempotencyKey(ctx.request);
    const { raw } = await readJsonBodyWithRaw(ctx.request);
    await assertNoForeignIdempotencyKey(ctx, 'auth.refresh', key, session.accountId, nowIso(ctx.now()));

    return runIdempotent(ctx, {
      scope: 'auth.refresh',
      accountId: session.accountId,
      requestBody: raw,
      handler: async (c) => {
        const now = c.now();
        const createdAt = nowIso(now);
        const frozenCtx = { ...c, now: () => now };
        const created = await createSessionRecord(frozenCtx, session.accountId, { ttlSeconds: 86_400 });
        await run(c.db, 'UPDATE sessions SET last_seen_at = ? WHERE id = ?', createdAt, created.sessionId);
        await run(
          c.db,
          `UPDATE sessions SET revoked_at = ?, revoked_reason = 'refreshed'
            WHERE id = ? AND revoked_at IS NULL`,
          createdAt,
          session.sessionId,
        );

        const userRow = await loadAccountRow(c, session.accountId);
        if (!userRow) throw new ApiError('unauthorized', 'Account not found');

        await writeAuditLog(c, {
          actorAccountId: session.accountId,
          actor: { accountId: session.accountId },
          action: 'auth.session.refresh',
          targetType: 'session',
          targetId: session.sessionId,
          result: 'success',
          details: { replacedBy: created.sessionId },
        });

        const sessionRow = {
          id: created.sessionId,
          account_id: session.accountId,
          created_at: createdAt,
          last_seen_at: createdAt,
          expires_at: created.expiresAt,
          revoked_at: null,
        };
        return {
          status: 200,
          body: buildAuthBody(userRow, sessionRow, created.token),
        };
      },
    });
  });

  // GET /v1/auth/sessions ----------------------------------------------------
  router.get('/v1/auth/sessions', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.sessions.list', { limit: 120, windowSeconds: 60, key: session.accountId });
    const { limit, cursor } = parsePagination(ctx.url);
    const scope = `auth.sessions:${session.accountId}`;

    const params = [session.accountId];
    let where = 'account_id = ?';
    if (cursor !== null) {
      const decoded = decodeCursor(scope, cursor);
      if (typeof decoded.c !== 'string' || typeof decoded.i !== 'string') {
        throw new ApiError('bad_request', 'Invalid cursor for this resource');
      }
      where += ' AND (created_at < ? OR (created_at = ? AND id < ?))';
      params.push(decoded.c, decoded.c, decoded.i);
    }

    const rows = await all(
      ctx.db,
      `SELECT id, account_id, created_at, last_seen_at, expires_at, revoked_at
         FROM sessions
        WHERE ${where}
        ORDER BY created_at DESC, id DESC
        LIMIT ?`,
      ...params,
      limit + 1,
    );
    const hasMore = rows.length > limit;
    const pageRows = hasMore ? rows.slice(0, limit) : rows;
    const lastRow = pageRows[pageRows.length - 1];
    const nextCursor =
      hasMore && lastRow ? encodeCursor(scope, { c: lastRow.created_at, i: lastRow.id }) : null;

    return ctx.json({ items: pageRows.map(toSession), nextCursor, hasMore });
  });

  // DELETE /v1/auth/sessions/{sessionId} ------------------------------------
  router.delete('/v1/auth/sessions/:sessionId', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.sessions.revoke', { limit: 60, windowSeconds: 60, key: session.accountId });
    const sessionId = assertUuid7(ctx.params.sessionId, 'path.sessionId');

    const target = await first(
      ctx.db,
      'SELECT id, account_id, revoked_at FROM sessions WHERE id = ?',
      sessionId,
    );
    if (!target) throw ApiError.notFound('Session not found');

    const isSelf = target.account_id === session.accountId;
    const isOperator = session.platformRole === 'operator';
    if (!isSelf && !isOperator) {
      await writeAuditLog(ctx, {
        actorAccountId: session.accountId,
        actor: { accountId: session.accountId },
        action: 'auth.session.revoke',
        targetType: 'session',
        targetId: target.id,
        result: 'denied',
        details: { reason: 'not_owner' },
      });
      throw ApiError.forbidden('You can only revoke your own sessions');
    }

    const nowText = nowIso(ctx.now());
    if (target.revoked_at === null) {
      await run(
        ctx.db,
        `UPDATE sessions SET revoked_at = ?, revoked_reason = ?
          WHERE id = ? AND revoked_at IS NULL`,
        nowText,
        isSelf ? 'revoked_by_user' : 'revoked_by_operator',
        target.id,
      );
    }
    await writeAuditLog(ctx, {
      actorAccountId: session.accountId,
      actor: { accountId: session.accountId, platformRole: session.platformRole },
      action: 'auth.session.revoke',
      targetType: 'session',
      targetId: target.id,
      result: 'success',
      details: isSelf ? null : { operator: true },
    });
    return ctx.empty(204);
  });

  // PATCH /v1/auth/password --------------------------------------------------
  router.patch('/v1/auth/password', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.password', { limit: 10, windowSeconds: 60, key: session.accountId });
    const body = await readJsonBody(ctx.request);

    assertKnownKeys(body, 'body', ['currentPassword', 'newPassword']);
    const currentPassword = assertString(body.currentPassword, 'body.currentPassword', { min: 1, max: 256 });
    const newPassword = assertString(body.newPassword, 'body.newPassword', { min: 12, max: 256 });

    const nowText = nowIso(ctx.now());
    const account = await first(
      ctx.db,
      'SELECT id, password_hash FROM accounts WHERE id = ?',
      session.accountId,
    );
    if (!account) throw new ApiError('unauthorized', 'Account not found');

    const currentOk = await verifyPassword(currentPassword, account.password_hash);
    if (!currentOk) {
      await writeAuditLog(ctx, {
        actorAccountId: session.accountId,
        actor: { accountId: session.accountId },
        action: 'auth.password.change',
        targetType: 'account',
        targetId: session.accountId,
        result: 'denied',
        details: { reason: 'invalid_current_password' },
      });
      throw new ApiError('unauthorized', 'Current password is incorrect');
    }

    const newHash = await hashPassword(newPassword);
    const results = await ctx.db.batch([
      ctx.db
        .prepare('UPDATE accounts SET password_hash = ?, token_epoch = token_epoch + 1, updated_at = ? WHERE id = ?')
        .bind(newHash, nowText, session.accountId),
      ctx.db
        .prepare(
          `UPDATE sessions SET revoked_at = ?, revoked_reason = 'password_changed'
            WHERE account_id = ? AND id <> ? AND revoked_at IS NULL`,
        )
        .bind(nowText, session.accountId, session.sessionId),
    ]);
    const revokedOtherSessions = results?.[1]?.meta?.changes ?? 0;

    await writeAuditLog(ctx, {
      actorAccountId: session.accountId,
      actor: { accountId: session.accountId },
      action: 'auth.password.change',
      targetType: 'account',
      targetId: session.accountId,
      result: 'success',
      details: { revokedOtherSessions },
    });
    return ctx.empty(204);
  });

  // DELETE /v1/account -------------------------------------------------------
  router.delete('/v1/account', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('account.delete', { limit: 5, windowSeconds: 60, key: session.accountId });
    const nowText = nowIso(ctx.now());

    // Only the authenticated caller's own account can ever be deleted; no
    // path/query/body identifier is trusted to select another account.
    const results = await ctx.db.batch([
      ctx.db
        .prepare(
          `UPDATE accounts
              SET status = 'deleted', deleted_at = ?, updated_at = ?,
                  avatar_url = NULL, avatar_storage_key = NULL, password_hash = NULL,
                  bio = '', status_message = ''
            WHERE id = ?`,
        )
        .bind(nowText, nowText, session.accountId),
      ctx.db.prepare('DELETE FROM oauth_identities WHERE account_id = ?').bind(session.accountId),
      ctx.db.prepare('DELETE FROM sessions WHERE account_id = ?').bind(session.accountId),
      ctx.db
        .prepare(
          `UPDATE servers SET status = 'deleted', deleted_at = ?, updated_at = ?
            WHERE owner_account_id = ? AND status <> 'deleted'`,
        )
        .bind(nowText, nowText, session.accountId),
    ]);
    const deletedServers = results?.[3]?.meta?.changes ?? 0;

    await writeAuditLog(ctx, {
      actorAccountId: session.accountId,
      actor: { accountId: session.accountId },
      action: 'account.delete',
      targetType: 'account',
      targetId: session.accountId,
      result: 'success',
      details: { deletedServers },
    });
    return ctx.empty(204);
  });
}
