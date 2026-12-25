// Test helpers: request dispatch, controllable clock, and DB seeding.

import { randomToken, sha256Hex, uuidv7 } from '../../src/auth/tokens.js';

export const TEST_ORIGIN = 'https://control.zfvoice.test';

/** Dispatches a request against an app created by createApp(). */
export function makeRequest(app, method, path, { body, rawBody, token, headers = {}, env = {} } = {}) {
  const h = new Headers(headers);
  if (token && !h.has('Authorization')) h.set('Authorization', `Bearer ${token}`);
  const init = { method: method.toUpperCase(), headers: h };
  if (rawBody !== undefined) {
    init.body = rawBody;
  } else if (body !== undefined) {
    init.body = JSON.stringify(body);
    if (!h.has('Content-Type')) h.set('Content-Type', 'application/json');
  }
  return app.fetch(new Request(`${TEST_ORIGIN}${path}`, init), env);
}

export async function readJson(response) {
  const text = await response.text();
  return text === '' ? null : JSON.parse(text);
}

/** Controllable clock for deterministic time-based tests. */
export function createClock(initial = '2026-12-25T08:00:00.000Z') {
  let current = new Date(initial).getTime();
  return {
    now: () => new Date(current),
    advance(seconds) {
      current += seconds * 1000;
    },
    set(iso) {
      current = new Date(iso).getTime();
    },
  };
}

/**
 * Inserts an active account row and returns its id. `now` defaults to a fixed
 * timestamp; pass the test clock's ISO string when the route compares times.
 */
export async function seedAccount(db, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  const now = overrides.now ?? '2026-12-25T08:00:00.000Z';
  const username = overrides.username ?? `u${id.replaceAll('-', '').slice(-10)}`;
  const displayName = overrides.displayName ?? `User ${id.slice(-6)}`;
  await db
    .prepare(
      `INSERT INTO accounts (id, username, email, display_name, password_hash, status, platform_role, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      username,
      overrides.email ?? null,
      displayName,
      overrides.passwordHash ?? null,
      overrides.status ?? 'active',
      overrides.platformRole ?? 'user',
      overrides.createdAt ?? now,
      overrides.updatedAt ?? now,
    )
    .run();
  return id;
}

/**
 * Creates a session for an account and returns `{ sessionId, token, tokenHash }`.
 * Only the SHA-256 hash is persisted, matching production storage.
 */
export async function seedSession(db, accountId, { now = '2026-12-25T08:00:00.000Z', ttlSeconds = 86400, revoked = false } = {}) {
  const sessionId = uuidv7();
  const token = randomToken();
  const tokenHash = await sha256Hex(token);
  const createdAt = new Date(now).toISOString();
  const expiresAt = new Date(new Date(now).getTime() + ttlSeconds * 1000).toISOString();
  await db
    .prepare(
      `INSERT INTO sessions (id, account_id, token_hash, remember_me, created_at, expires_at, revoked_at, revoked_reason)
       VALUES (?, ?, ?, 0, ?, ?, ?, ?)`,
    )
    .bind(sessionId, accountId, tokenHash, createdAt, expiresAt, revoked ? createdAt : null, revoked ? 'test_revoked' : null)
    .run();
  return { sessionId, token, tokenHash };
}
