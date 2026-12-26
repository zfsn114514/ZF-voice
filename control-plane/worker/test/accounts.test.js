// Tests for the account / session / password domain routes (B-03).
// Exercises the real migration schema via the in-memory D1 harness.

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import {
  registerAccountRoutes,
  hashPassword,
  verifyPassword,
} from '../src/routes/accounts.js';
import { sha256Hex, uuidv7, isUuid7 } from '../src/auth/tokens.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';
const P1 = 'correct-horse-battery';
const P2 = 'another-strong-password';
const PASSWORD_HASH_RE = /^pbkdf2-sha256\$100000\$[A-Za-z0-9_-]{22}\$[A-Za-z0-9_-]{43}$/;

const USER_KEYS = ['userId', 'username', 'displayName', 'avatarUrl', 'accountStatus', 'createdAt', 'updatedAt'];
const SESSION_KEYS = ['sessionId', 'userId', 'deviceLabel', 'createdAt', 'lastSeenAt', 'expiresAt', 'revokedAt'];
const AUTH_KEYS = ['user', 'session', 'sessionToken', 'token'];
const PAGE_KEYS = ['items', 'nextCursor', 'hasMore'];
const ERROR_KEYS = ['code', 'message', 'requestId'];

function assertKeys(object, expected) {
  assert.deepEqual(Object.keys(object).sort(), [...expected].sort());
}

function makeApp(overrides = {}) {
  const db = overrides.db ?? createMemoryD1();
  const clock = overrides.clock ?? createClock(T0);
  const app = createApp({
    db,
    now: clock.now,
    registerRoutes: (router, deps) => registerAccountRoutes(router, deps),
  });
  return { app, db, clock };
}

function registerRequest(app, { username = 'alice_01', displayName = 'Alice', password = P1, key = uuidv7(), extra = {}, rawBody, headers = {} } = {}) {
  const h = { ...headers };
  if (key !== null) h['Idempotency-Key'] = key;
  if (rawBody !== undefined) {
    return makeRequest(app, 'POST', '/v1/auth/register', { rawBody, headers: h });
  }
  return makeRequest(app, 'POST', '/v1/auth/register', {
    body: { username, displayName, password, ...extra },
    headers: h,
  });
}

function loginRequest(app, { username = 'alice_01', password = P1, key = uuidv7(), rawBody, headers = {} } = {}) {
  const h = { ...headers };
  if (key !== null) h['Idempotency-Key'] = key;
  if (rawBody !== undefined) {
    return makeRequest(app, 'POST', '/v1/auth/login', { rawBody, headers: h });
  }
  return makeRequest(app, 'POST', '/v1/auth/login', { body: { username, password }, headers: h });
}

function assertAuthBodyShape(body) {
  assertKeys(body, AUTH_KEYS);
  assertKeys(body.user, USER_KEYS);
  assertKeys(body.session, SESSION_KEYS);
  assert.ok(isUuid7(body.user.userId));
  assert.ok(isUuid7(body.session.sessionId));
  assert.equal(body.session.userId, body.user.userId);
  assert.equal(body.user.accountStatus, 'active');
  assert.equal(body.session.deviceLabel, null);
  assert.equal(body.session.revokedAt, null);
  assert.equal(typeof body.sessionToken, 'string');
  assert.ok(body.sessionToken.length >= 16 && body.sessionToken.length <= 4096);
  assert.ok(!isUuid7(body.sessionToken));
  // 未配置 VOICE_TRUST_SECRET 时 token 为 null；配置后必须是三段式 JWT。
  if (body.token !== null) {
    assert.equal(typeof body.token, 'string');
    assert.equal(body.token.split('.').length, 3);
  }
}

test('password hashing uses PBKDF2-SHA256 with 100k iterations, random salt and constant-time verification', async () => {
  const hashA = await hashPassword(P1);
  const hashB = await hashPassword(P1);
  assert.match(hashA, PASSWORD_HASH_RE);
  assert.ok(hashA.length <= 255);
  assert.notEqual(hashA, hashB, 'salts must be random');
  assert.ok(!hashA.includes(P1));
  assert.equal(await verifyPassword(P1, hashA), true);
  assert.equal(await verifyPassword(P2, hashA), false);
  assert.equal(await verifyPassword(P1, hashB), true);
  // Tampered / malformed stored hashes fail closed without throwing.
  const tampered = `${hashA.slice(0, -1)}${hashA.endsWith('A') ? 'B' : 'A'}`;
  assert.equal(await verifyPassword(P1, tampered), false);
  assert.equal(await verifyPassword(P1, 'plain-text-password'), false);
  assert.equal(await verifyPassword(P1, null), false);
  assert.equal(await verifyPassword(P1, 'pbkdf2-sha256$100000$not-valid'), false);
});

test('POST /v1/auth/register creates account, session and idempotency record (201)', async () => {
  const { app, db } = makeApp();
  const key = uuidv7();
  const response = await registerRequest(app, { key });
  assert.equal(response.status, 201);
  assert.equal(response.headers.get('Idempotency-Replayed'), null);
  assert.equal(response.headers.get('X-Protocol-Version'), '1');
  assert.equal(response.headers.get('Cache-Control'), 'no-store');
  assert.equal(response.headers.get('X-RateLimit-Limit'), '10');
  assert.ok(isUuid7(response.headers.get('X-Request-Id')));

  const body = await readJson(response);
  assertAuthBodyShape(body);
  assert.equal(body.user.username, 'alice_01');
  assert.equal(body.user.displayName, 'Alice');
  assert.equal(body.user.avatarUrl, null);
  assert.equal(body.user.createdAt, T0);
  assert.equal(body.user.updatedAt, T0);
  assert.equal(body.session.createdAt, T0);
  assert.equal(body.session.lastSeenAt, T0);
  assert.equal(body.session.expiresAt, '2026-12-26T08:00:00.000Z');

  // Password is stored only as a PBKDF2 hash; token only as its SHA-256 hash.
  const account = await db
    .prepare('SELECT * FROM accounts WHERE id = ?')
    .bind(body.user.userId)
    .first();
  assert.match(account.password_hash, PASSWORD_HASH_RE);
  assert.ok(!account.password_hash.includes(P1));
  assert.equal(account.status, 'active');
  assert.equal(account.platform_role, 'user');
  assert.equal(account.email, null);
  assert.equal(account.avatar_url, null);
  assert.equal(account.bio, '');
  assert.equal(account.status_message, '');
  assert.equal(account.profile_version, 1);

  const session = await db
    .prepare('SELECT * FROM sessions WHERE id = ?')
    .bind(body.session.sessionId)
    .first();
  assert.equal(session.account_id, body.user.userId);
  assert.equal(session.token_hash, await sha256Hex(body.sessionToken));
  assert.notEqual(session.token_hash, body.sessionToken);
  assert.equal(session.revoked_at, null);

  const idem = await db
    .prepare("SELECT * FROM idempotency_keys WHERE scope = 'auth.register' AND key = ?")
    .bind(key)
    .first();
  assert.equal(idem.account_id, body.user.userId);
  assert.match(idem.request_hash, /^[0-9a-f]{64}$/);
  assert.equal(idem.response_status, 201);
  assert.equal(JSON.parse(idem.response_body_json).sessionToken, body.sessionToken);

  const audit = await db
    .prepare("SELECT * FROM audit_logs WHERE action = 'auth.register'")
    .first();
  assert.equal(audit.result, 'success');
  assert.equal(audit.target_type, 'account');
  assert.equal(audit.target_id, body.user.userId);
  assert.ok(!JSON.stringify(audit).includes(P1));
  assert.ok(!JSON.stringify(audit).includes(body.sessionToken));
});

test('POST /v1/auth/register validates payload and requires a UUIDv7 Idempotency-Key', async () => {
  const { app, db } = makeApp();

  const missingKey = await registerRequest(app, { key: null });
  assert.equal(missingKey.status, 400);
  const missingBody = await readJson(missingKey);
  assert.equal(missingBody.error.code, 'bad_request');
  assertKeys(missingBody.error, ['code', 'details', 'message', 'requestId']);
  assert.equal(missingBody.error.details.field, 'header.Idempotency-Key');
  assert.equal(missingBody.error.requestId, missingKey.headers.get('X-Request-Id'));

  const badKey = await registerRequest(app, { key: 'not-a-uuid' });
  assert.equal(badKey.status, 400);
  assert.equal((await readJson(badKey)).error.code, 'bad_request');

  const shortPassword = await registerRequest(app, { password: 'short' });
  assert.equal(shortPassword.status, 400);
  const shortBody = await readJson(shortPassword);
  assert.equal(shortBody.error.code, 'validation_error');
  assert.equal(shortBody.error.details.field, 'body.password');

  const badUsername = await registerRequest(app, { username: 'bad name!' });
  assert.equal(badUsername.status, 400);
  const badUsernameBody = await readJson(badUsername);
  assert.equal(badUsernameBody.error.code, 'validation_error');
  assert.equal(badUsernameBody.error.details.field, 'body.username');

  const badDisplay = await registerRequest(app, { displayName: '' });
  assert.equal(badDisplay.status, 400);
  assert.equal((await readJson(badDisplay)).error.code, 'validation_error');

  const unknownField = await registerRequest(app, { extra: { email: 'a@b.c' } });
  assert.equal(unknownField.status, 400);
  const unknownBody = await readJson(unknownField);
  assert.equal(unknownBody.error.code, 'validation_error');
  assert.equal(unknownBody.error.details.field, 'body.email');

  const longInvite = await registerRequest(app, { extra: { invitationCode: 'x'.repeat(65) } });
  assert.equal(longInvite.status, 400);
  assert.equal((await readJson(longInvite)).error.code, 'validation_error');

  const arrayBody = await makeRequest(app, 'POST', '/v1/auth/register', {
    rawBody: '[1,2]',
    headers: { 'Idempotency-Key': uuidv7(), 'Content-Type': 'application/json' },
  });
  assert.equal(arrayBody.status, 400);
  assert.equal((await readJson(arrayBody)).error.code, 'validation_error');

  const invalidJson = await registerRequest(app, { rawBody: '{not-json' });
  assert.equal(invalidJson.status, 400);
  assert.equal((await readJson(invalidJson)).error.code, 'bad_request');

  const count = await db.prepare('SELECT COUNT(*) AS n FROM accounts').first();
  assert.equal(count.n, 0);
});

test('POST /v1/auth/register rejects duplicate username (case-insensitive) with 409 conflict', async () => {
  const { app, db } = makeApp();
  const first = await registerRequest(app, { key: uuidv7() });
  assert.equal(first.status, 201);

  const duplicate = await registerRequest(app, { key: uuidv7() });
  assert.equal(duplicate.status, 409);
  const duplicateBody = await readJson(duplicate);
  assert.equal(duplicateBody.error.code, 'conflict');
  assertKeys(duplicateBody.error, ERROR_KEYS);

  const caseDuplicate = await registerRequest(app, { username: 'ALICE_01', key: uuidv7() });
  assert.equal(caseDuplicate.status, 409);
  assert.equal((await readJson(caseDuplicate)).error.code, 'conflict');

  const count = await db.prepare('SELECT COUNT(*) AS n FROM accounts').first();
  assert.equal(count.n, 1);
});

test('POST /v1/auth/register replays identical requests and rejects key reuse with a different payload', async () => {
  const { app, db, clock } = makeApp();
  const key = uuidv7();
  const first = await registerRequest(app, { key });
  assert.equal(first.status, 201);
  const firstBody = await readJson(first);

  const replay = await registerRequest(app, { key });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), firstBody);

  const conflict = await registerRequest(app, { key, username: 'bob_02', displayName: 'Bob' });
  assert.equal(conflict.status, 409);
  assert.equal((await readJson(conflict)).error.code, 'idempotency_conflict');

  const accounts = await db.prepare('SELECT COUNT(*) AS n FROM accounts').first();
  const sessions = await db.prepare('SELECT COUNT(*) AS n FROM sessions').first();
  const idem = await db.prepare('SELECT COUNT(*) AS n FROM idempotency_keys').first();
  assert.equal(accounts.n, 1);
  assert.equal(sessions.n, 1);
  assert.equal(idem.n, 1);

  // After the 24h idempotency TTL the same key can be used for a fresh request.
  clock.advance(86_400 + 1);
  const afterExpiry = await registerRequest(app, { key, username: 'bob_02', displayName: 'Bob' });
  assert.equal(afterExpiry.status, 201);
  assert.equal(afterExpiry.headers.get('Idempotency-Replayed'), null);
  const afterBody = await readJson(afterExpiry);
  assert.equal(afterBody.user.username, 'bob_02');
  assert.notEqual(afterBody.user.userId, firstBody.user.userId);
});

test('POST /v1/auth/login authenticates, issues a new session and replays idempotently', async () => {
  const { app, db } = makeApp();
  const registered = await readJson(await registerRequest(app, { key: uuidv7() }));
  const loginKey = uuidv7();

  const response = await loginRequest(app, { key: loginKey });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('Idempotency-Replayed'), null);
  const body = await readJson(response);
  assertAuthBodyShape(body);
  assert.equal(body.user.userId, registered.user.userId);
  assert.equal(body.user.username, 'alice_01');
  assert.equal(body.user.displayName, 'Alice');
  assert.equal(body.user.createdAt, T0);
  assert.notEqual(body.session.sessionId, registered.session.sessionId);
  assert.notEqual(body.sessionToken, registered.sessionToken);
  assert.equal(body.session.createdAt, T0);
  assert.equal(body.session.lastSeenAt, T0);
  assert.equal(body.session.expiresAt, '2026-12-26T08:00:00.000Z');

  const sessions = await db.prepare('SELECT COUNT(*) AS n FROM sessions').first();
  assert.equal(sessions.n, 2);
  const audit = await db
    .prepare("SELECT * FROM audit_logs WHERE action = 'auth.login' AND result = 'success'")
    .first();
  assert.equal(audit.target_type, 'session');
  assert.equal(audit.target_id, body.session.sessionId);

  // Identical retry returns the exact same session token and creates no extra session.
  const replay = await loginRequest(app, { key: loginKey });
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), body);
  assert.equal((await db.prepare('SELECT COUNT(*) AS n FROM sessions').first()).n, 2);

  // Same key, same principal, different raw payload -> idempotency_conflict.
  const differentRaw = await loginRequest(app, {
    key: loginKey,
    rawBody: `{ "username": "alice_01", "password": "${P1}" }`,
  });
  assert.equal(differentRaw.status, 409);
  assert.equal((await readJson(differentRaw)).error.code, 'idempotency_conflict');

  // Same key reused by a different principal -> idempotency_conflict.
  const bob = await registerRequest(app, { key: uuidv7(), username: 'bob_02', displayName: 'Bob' });
  assert.equal(bob.status, 201);
  const crossPrincipal = await loginRequest(app, { key: loginKey, username: 'bob_02' });
  assert.equal(crossPrincipal.status, 409);
  assert.equal((await readJson(crossPrincipal)).error.code, 'idempotency_conflict');

  const missingKey = await loginRequest(app, { key: null });
  assert.equal(missingKey.status, 400);
  assert.equal((await readJson(missingKey)).error.code, 'bad_request');
  const malformedKey = await loginRequest(app, { key: 'abc' });
  assert.equal(malformedKey.status, 400);
  assert.equal((await readJson(malformedKey)).error.code, 'bad_request');
});

test('POST /v1/auth/login rejects bad credentials, suspended and deleted accounts', async () => {
  const { app, db } = makeApp();
  const passwordHash = await hashPassword(P1);
  await seedAccount(db, { username: 'alice_01', passwordHash, now: T0 });

  const wrongPassword = await loginRequest(app, { key: uuidv7(), password: P2 });
  assert.equal(wrongPassword.status, 401);
  const wrongBody = await readJson(wrongPassword);
  assert.equal(wrongBody.error.code, 'unauthorized');

  const unknownUser = await loginRequest(app, { key: uuidv7(), username: 'nobody_99' });
  assert.equal(unknownUser.status, 401);
  const unknownBody = await readJson(unknownUser);
  assert.equal(unknownBody.error.code, 'unauthorized');
  assert.equal(wrongBody.error.message, unknownBody.error.message, 'must not distinguish unknown user from wrong password');

  const deniedAudit = await db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE action = 'auth.login' AND result = 'denied'")
    .first();
  assert.equal(deniedAudit.n, 2);
  const auditText = JSON.stringify(
    (await db.prepare("SELECT * FROM audit_logs WHERE action = 'auth.login'").all()).results,
  );
  assert.ok(!auditText.includes(P1));
  assert.ok(!auditText.includes(P2));

  // Suspended account with correct password -> 403 forbidden.
  await seedAccount(db, {
    username: 'suspended_1',
    passwordHash,
    status: 'suspended',
    now: T0,
  });
  const suspended = await loginRequest(app, { key: uuidv7(), username: 'suspended_1' });
  assert.equal(suspended.status, 403);
  assert.equal((await readJson(suspended)).error.code, 'forbidden');

  // Suspended account with wrong password still returns 401 (no status leak).
  const suspendedWrong = await loginRequest(app, { key: uuidv7(), username: 'suspended_1', password: P2 });
  assert.equal(suspendedWrong.status, 401);

  // Soft-deleted account -> 401 unauthorized.
  const deleted = await registerRequest(app, { key: uuidv7(), username: 'deleted_1', displayName: 'Del' });
  assert.equal(deleted.status, 201);
  await db
    .prepare("UPDATE accounts SET status = 'deleted', deleted_at = ? WHERE username = 'deleted_1'")
    .bind(T0)
    .run();
  const deletedLogin = await loginRequest(app, { key: uuidv7(), username: 'deleted_1' });
  assert.equal(deletedLogin.status, 401);
  assert.equal((await readJson(deletedLogin)).error.code, 'unauthorized');
});

test('POST /v1/auth/login is rate limited to 10 attempts per 60s window with 429 and Retry-After', async () => {
  const { app, db, clock } = makeApp();
  const passwordHash = await hashPassword(P1);
  await seedAccount(db, { username: 'alice_01', passwordHash, now: T0 });

  for (let i = 0; i < 10; i += 1) {
    const attempt = await loginRequest(app, { key: uuidv7(), password: P2 });
    assert.equal(attempt.status, 401);
    assert.equal(attempt.headers.get('X-RateLimit-Limit'), '10');
    assert.equal(attempt.headers.get('X-RateLimit-Remaining'), String(9 - i));
  }

  const limited = await loginRequest(app, { key: uuidv7() });
  assert.equal(limited.status, 429);
  const body = await readJson(limited);
  assert.equal(body.error.code, 'rate_limited');
  assertKeys(body.error, ['code', 'message', 'details', 'requestId']);
  assert.ok(Number(limited.headers.get('Retry-After')) >= 1);
  assert.equal(limited.headers.get('X-RateLimit-Remaining'), '0');

  clock.advance(60);
  const nextWindow = await loginRequest(app, { key: uuidv7() });
  assert.equal(nextWindow.status, 200);
});

test('POST /v1/auth/logout revokes only the current session and GET /v1/auth/me returns User', async () => {
  const { app, db } = makeApp();
  const registered = await readJson(await registerRequest(app, { key: uuidv7() }));
  const token = registered.sessionToken;
  const second = await readJson(await loginRequest(app, { key: uuidv7() }));

  const me = await makeRequest(app, 'GET', '/v1/auth/me', { token });
  assert.equal(me.status, 200);
  const meBody = await readJson(me);
  assertKeys(meBody, USER_KEYS);
  assert.equal(meBody.userId, registered.user.userId);
  assert.equal(meBody.username, 'alice_01');
  assert.equal(meBody.displayName, 'Alice');
  assert.equal(meBody.avatarUrl, null);
  assert.equal(meBody.accountStatus, 'active');
  assert.equal(meBody.createdAt, T0);
  assert.equal(meBody.updatedAt, T0);

  const logout = await makeRequest(app, 'POST', '/v1/auth/logout', { token });
  assert.equal(logout.status, 204);
  assert.equal(await logout.text(), '');
  assert.equal(logout.headers.get('X-Protocol-Version'), '1');
  assert.ok(isUuid7(logout.headers.get('X-Request-Id')));

  const afterLogout = await makeRequest(app, 'GET', '/v1/auth/me', { token });
  assert.equal(afterLogout.status, 401);
  assert.equal((await readJson(afterLogout)).error.code, 'unauthorized');

  // Other sessions stay valid.
  const stillValid = await makeRequest(app, 'GET', '/v1/auth/me', { token: second.sessionToken });
  assert.equal(stillValid.status, 200);

  const row = await db
    .prepare('SELECT revoked_at, revoked_reason FROM sessions WHERE id = ?')
    .bind(registered.session.sessionId)
    .first();
  assert.equal(row.revoked_at, T0);
  assert.equal(row.revoked_reason, 'logout');

  const audit = await db
    .prepare("SELECT * FROM audit_logs WHERE action = 'auth.logout'")
    .first();
  assert.equal(audit.result, 'success');
  assert.equal(audit.target_id, registered.session.sessionId);

  const again = await makeRequest(app, 'POST', '/v1/auth/logout', { token });
  assert.equal(again.status, 401);
  assert.equal((await readJson(again)).error.code, 'unauthorized');
});

test('POST /v1/auth/sessions/refresh rotates the token and revokes the old one', async () => {
  const { app, db } = makeApp();
  const registered = await readJson(await registerRequest(app, { key: uuidv7() }));
  const token1 = registered.sessionToken;
  const session1 = registered.session.sessionId;

  const missingKey = await makeRequest(app, 'POST', '/v1/auth/sessions/refresh', { token: token1 });
  assert.equal(missingKey.status, 400);
  assert.equal((await readJson(missingKey)).error.code, 'bad_request');

  const refreshKey = uuidv7();
  const refreshed = await makeRequest(app, 'POST', '/v1/auth/sessions/refresh', {
    token: token1,
    headers: { 'Idempotency-Key': refreshKey },
  });
  assert.equal(refreshed.status, 200);
  const body = await readJson(refreshed);
  assertAuthBodyShape(body);
  assert.equal(body.user.userId, registered.user.userId);
  assert.notEqual(body.session.sessionId, session1);
  assert.notEqual(body.sessionToken, token1);
  const token2 = body.sessionToken;

  const oldRow = await db
    .prepare('SELECT revoked_at, revoked_reason FROM sessions WHERE id = ?')
    .bind(session1)
    .first();
  assert.equal(oldRow.revoked_at, T0);
  assert.equal(oldRow.revoked_reason, 'refreshed');

  const oldTokenUse = await makeRequest(app, 'GET', '/v1/auth/me', { token: token1 });
  assert.equal(oldTokenUse.status, 401);
  assert.equal((await readJson(oldTokenUse)).error.code, 'unauthorized');

  const newTokenUse = await makeRequest(app, 'GET', '/v1/auth/me', { token: token2 });
  assert.equal(newTokenUse.status, 200);

  // Replay with the same key returns the stored AuthResponse and creates no new session.
  const replay = await makeRequest(app, 'POST', '/v1/auth/sessions/refresh', {
    token: token2,
    headers: { 'Idempotency-Key': refreshKey },
  });
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), body);
  const sessionCount = await db.prepare('SELECT COUNT(*) AS n FROM sessions').first();
  assert.equal(sessionCount.n, 2);

  // Revoked/unknown tokens cannot refresh.
  const revokedRefresh = await makeRequest(app, 'POST', '/v1/auth/sessions/refresh', {
    token: token1,
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(revokedRefresh.status, 401);
});

test('GET /v1/auth/sessions paginates with cursors bound to the account', async () => {
  const { app, db } = makeApp();
  const aliceId = await seedAccount(db, { username: 'alice_01', now: T0 });
  const bobId = await seedAccount(db, { username: 'bob_02', now: T0 });

  const aliceSessions = [];
  const times = [
    '2026-12-25T07:00:00.000Z',
    '2026-12-25T07:01:00.000Z',
    '2026-12-25T07:02:00.000Z',
    '2026-12-25T07:03:00.000Z',
    '2026-12-25T07:04:00.000Z',
  ];
  for (const now of times) {
    aliceSessions.push(await seedSession(db, aliceId, { now, ttlSeconds: 86_400 }));
  }
  const bob1 = await seedSession(db, bobId, { now: '2026-12-25T07:05:00.000Z' });
  await seedSession(db, bobId, { now: '2026-12-25T07:06:00.000Z' });

  const token = aliceSessions[4].token;

  const unauth = await makeRequest(app, 'GET', '/v1/auth/sessions');
  assert.equal(unauth.status, 401);
  assert.equal((await readJson(unauth)).error.code, 'unauthorized');

  const page1 = await makeRequest(app, 'GET', '/v1/auth/sessions?limit=2', { token });
  assert.equal(page1.status, 200);
  const p1 = await readJson(page1);
  assertKeys(p1, PAGE_KEYS);
  assert.equal(p1.items.length, 2);
  assert.equal(p1.hasMore, true);
  assert.equal(typeof p1.nextCursor, 'string');
  assert.equal(p1.items[0].createdAt, '2026-12-25T07:04:00.000Z');
  assert.equal(p1.items[1].createdAt, '2026-12-25T07:03:00.000Z');
  for (const item of p1.items) {
    assertKeys(item, SESSION_KEYS);
    assert.equal(item.userId, aliceId);
    assert.equal(item.deviceLabel, null);
    assert.equal(item.revokedAt, null);
    assert.equal(typeof item.lastSeenAt, 'string');
    assert.equal(typeof item.expiresAt, 'string');
    assert.ok(isUuid7(item.sessionId));
  }

  const page2 = await makeRequest(app, 'GET', `/v1/auth/sessions?limit=2&cursor=${p1.nextCursor}`, { token });
  assert.equal(page2.status, 200);
  const p2 = await readJson(page2);
  assert.equal(p2.items.length, 2);
  assert.equal(p2.hasMore, true);
  assert.equal(p2.items[0].createdAt, '2026-12-25T07:02:00.000Z');
  assert.equal(p2.items[1].createdAt, '2026-12-25T07:01:00.000Z');

  const page3 = await makeRequest(app, 'GET', `/v1/auth/sessions?limit=2&cursor=${p2.nextCursor}`, { token });
  assert.equal(page3.status, 200);
  const p3 = await readJson(page3);
  assert.equal(p3.items.length, 1);
  assert.equal(p3.hasMore, false);
  assert.equal(p3.nextCursor, null);
  assert.equal(p3.items[0].createdAt, '2026-12-25T07:00:00.000Z');
  assert.equal(p3.items[0].sessionId, aliceSessions[0].sessionId);

  // Cursor from another principal's scope is rejected.
  const bobPage = await makeRequest(app, 'GET', '/v1/auth/sessions?limit=1', { token: bob1.token });
  const bobCursor = (await readJson(bobPage)).nextCursor;
  assert.equal(typeof bobCursor, 'string');
  const crossUser = await makeRequest(app, 'GET', `/v1/auth/sessions?cursor=${bobCursor}`, { token });
  assert.equal(crossUser.status, 400);
  assert.equal((await readJson(crossUser)).error.code, 'bad_request');

  const badCursor = await makeRequest(app, 'GET', '/v1/auth/sessions?cursor=aaaa', { token });
  assert.equal(badCursor.status, 400);
  assert.equal((await readJson(badCursor)).error.code, 'bad_request');

  const badLimit = await makeRequest(app, 'GET', '/v1/auth/sessions?limit=101', { token });
  assert.equal(badLimit.status, 400);
  assert.equal((await readJson(badLimit)).error.code, 'validation_error');

  const zeroLimit = await makeRequest(app, 'GET', '/v1/auth/sessions?limit=0', { token });
  assert.equal(zeroLimit.status, 400);
  assert.equal((await readJson(zeroLimit)).error.code, 'validation_error');
});

test('DELETE /v1/auth/sessions/{sessionId} allows only the owner or a platform operator', async () => {
  const { app, db } = makeApp();
  const aliceId = await seedAccount(db, { username: 'alice_01', now: T0 });
  const bobId = await seedAccount(db, { username: 'bob_02', now: T0 });
  const opId = await seedAccount(db, { username: 'operator_1', platformRole: 'operator', now: T0 });

  const alice1 = await seedSession(db, aliceId, { now: T0 });
  const alice2 = await seedSession(db, aliceId, { now: T0 });
  const bob1 = await seedSession(db, bobId, { now: T0 });
  const op1 = await seedSession(db, opId, { now: T0 });

  const unauth = await makeRequest(app, 'DELETE', `/v1/auth/sessions/${bob1.sessionId}`);
  assert.equal(unauth.status, 401);

  const badId = await makeRequest(app, 'DELETE', '/v1/auth/sessions/not-a-uuid', { token: alice1.token });
  assert.equal(badId.status, 400);
  assert.equal((await readJson(badId)).error.code, 'validation_error');

  const unknown = await makeRequest(app, 'DELETE', `/v1/auth/sessions/${uuidv7()}`, { token: alice1.token });
  assert.equal(unknown.status, 404);
  assert.equal((await readJson(unknown)).error.code, 'not_found');

  // Alice cannot revoke Bob's session.
  const forbidden = await makeRequest(app, 'DELETE', `/v1/auth/sessions/${bob1.sessionId}`, {
    token: alice1.token,
  });
  assert.equal(forbidden.status, 403);
  assert.equal((await readJson(forbidden)).error.code, 'forbidden');
  const bobStillWorks = await makeRequest(app, 'GET', '/v1/auth/me', { token: bob1.token });
  assert.equal(bobStillWorks.status, 200);
  const deniedAudit = await db
    .prepare("SELECT * FROM audit_logs WHERE action = 'auth.session.revoke' AND result = 'denied'")
    .first();
  assert.equal(deniedAudit.actor_account_id, aliceId);
  assert.equal(deniedAudit.target_id, bob1.sessionId);

  // Alice revokes her own other session.
  const selfRevoke = await makeRequest(app, 'DELETE', `/v1/auth/sessions/${alice2.sessionId}`, {
    token: alice1.token,
  });
  assert.equal(selfRevoke.status, 204);
  const alice2Use = await makeRequest(app, 'GET', '/v1/auth/me', { token: alice2.token });
  assert.equal(alice2Use.status, 401);
  const alice1Use = await makeRequest(app, 'GET', '/v1/auth/me', { token: alice1.token });
  assert.equal(alice1Use.status, 200);

  // Platform operator can revoke another user's session.
  const opRevoke = await makeRequest(app, 'DELETE', `/v1/auth/sessions/${alice1.sessionId}`, {
    token: op1.token,
  });
  assert.equal(opRevoke.status, 204);
  const alice1After = await makeRequest(app, 'GET', '/v1/auth/me', { token: alice1.token });
  assert.equal(alice1After.status, 401);

  const row = await db
    .prepare('SELECT revoked_at, revoked_reason FROM sessions WHERE id = ?')
    .bind(alice1.sessionId)
    .first();
  assert.equal(row.revoked_at, T0);
  assert.equal(row.revoked_reason, 'revoked_by_operator');

  // Revoking an already-revoked session is idempotent (still 204).
  const again = await makeRequest(app, 'DELETE', `/v1/auth/sessions/${alice1.sessionId}`, {
    token: op1.token,
  });
  assert.equal(again.status, 204);
});

test('PATCH /v1/auth/password verifies the current password, updates the hash and revokes other sessions', async () => {
  const { app, db } = makeApp();
  const registered = await readJson(await registerRequest(app, { key: uuidv7() }));
  const token1 = registered.sessionToken;
  const accountId = registered.user.userId;
  const token2 = (await readJson(await loginRequest(app, { key: uuidv7() }))).sessionToken;

  const before = await db
    .prepare('SELECT password_hash FROM accounts WHERE id = ?')
    .bind(accountId)
    .first();

  const unauth = await makeRequest(app, 'PATCH', '/v1/auth/password', {
    body: { currentPassword: P1, newPassword: P2 },
  });
  assert.equal(unauth.status, 401);

  const wrongCurrent = await makeRequest(app, 'PATCH', '/v1/auth/password', {
    token: token1,
    body: { currentPassword: 'wrong-password-123', newPassword: P2 },
  });
  assert.equal(wrongCurrent.status, 401);
  assert.equal((await readJson(wrongCurrent)).error.code, 'unauthorized');

  const shortNew = await makeRequest(app, 'PATCH', '/v1/auth/password', {
    token: token1,
    body: { currentPassword: P1, newPassword: 'short' },
  });
  assert.equal(shortNew.status, 400);
  const shortBody = await readJson(shortNew);
  assert.equal(shortBody.error.code, 'validation_error');
  assert.equal(shortBody.error.details.field, 'body.newPassword');

  const unknownField = await makeRequest(app, 'PATCH', '/v1/auth/password', {
    token: token1,
    body: { currentPassword: P1, newPassword: P2, extra: true },
  });
  assert.equal(unknownField.status, 400);
  assert.equal((await readJson(unknownField)).error.code, 'validation_error');

  const missingField = await makeRequest(app, 'PATCH', '/v1/auth/password', {
    token: token1,
    body: { newPassword: P2 },
  });
  assert.equal(missingField.status, 400);
  assert.equal((await readJson(missingField)).error.code, 'validation_error');

  const success = await makeRequest(app, 'PATCH', '/v1/auth/password', {
    token: token1,
    body: { currentPassword: P1, newPassword: P2 },
  });
  assert.equal(success.status, 204);
  assert.equal(await success.text(), '');

  // Current session remains valid; other sessions are revoked.
  const currentUse = await makeRequest(app, 'GET', '/v1/auth/me', { token: token1 });
  assert.equal(currentUse.status, 200);
  const otherUse = await makeRequest(app, 'GET', '/v1/auth/me', { token: token2 });
  assert.equal(otherUse.status, 401);
  assert.equal((await readJson(otherUse)).error.code, 'unauthorized');

  const after = await db
    .prepare('SELECT password_hash, updated_at FROM accounts WHERE id = ?')
    .bind(accountId)
    .first();
  assert.match(after.password_hash, PASSWORD_HASH_RE);
  assert.notEqual(after.password_hash, before.password_hash);
  assert.equal(await verifyPassword(P2, after.password_hash), true);
  assert.equal(await verifyPassword(P1, after.password_hash), false);

  const oldLogin = await loginRequest(app, { key: uuidv7(), password: P1 });
  assert.equal(oldLogin.status, 401);
  const newLogin = await loginRequest(app, { key: uuidv7(), password: P2 });
  assert.equal(newLogin.status, 200);

  const audit = await db
    .prepare("SELECT * FROM audit_logs WHERE action = 'auth.password.change' AND result = 'success'")
    .first();
  assert.equal(audit.actor_account_id, accountId);
  assert.equal(JSON.parse(audit.details_json).revokedOtherSessions, 1);
  assert.ok(!JSON.stringify(audit).includes(P1));
  assert.ok(!JSON.stringify(audit).includes(P2));
  const deniedAudit = await db
    .prepare("SELECT * FROM audit_logs WHERE action = 'auth.password.change' AND result = 'denied'")
    .first();
  assert.equal(deniedAudit.actor_account_id, accountId);
});

test('DELETE /v1/account soft-deletes only the caller and cascades identities, sessions and avatar metadata', async () => {
  const { app, db } = makeApp();
  const registered = await readJson(await registerRequest(app, { key: uuidv7() }));
  const accountId = registered.user.userId;
  const token1 = registered.sessionToken;
  const token2 = (await readJson(await loginRequest(app, { key: uuidv7() }))).sessionToken;

  // Give the account an avatar URL and a linked OAuth identity to verify cleanup.
  await db
    .prepare("UPDATE accounts SET avatar_url = 'https://cdn.example.com/a.png', bio = 'bio', status_message = 'hi' WHERE id = ?")
    .bind(accountId)
    .run();
  await db
    .prepare(
      `INSERT INTO oauth_identities (id, account_id, provider, provider_subject, created_at, linked_at)
       VALUES (?, ?, 'github', 'subject-alice', ?, ?)`,
    )
    .bind(uuidv7(), accountId, T0, T0)
    .run();

  const bobId = await seedAccount(db, { username: 'bob_02', now: T0 });
  const bobSession = await seedSession(db, bobId, { now: T0 });

  const unauth = await makeRequest(app, 'DELETE', '/v1/account');
  assert.equal(unauth.status, 401);
  assert.equal((await readJson(unauth)).error.code, 'unauthorized');

  // Passing another userId in the query must never delete that user.
  const deleted = await makeRequest(app, 'DELETE', `/v1/account?userId=${bobId}`, { token: token1 });
  assert.equal(deleted.status, 204);
  assert.equal(await deleted.text(), '');
  assert.equal(deleted.headers.get('X-Protocol-Version'), '1');

  const bobRow = await db.prepare('SELECT status FROM accounts WHERE id = ?').bind(bobId).first();
  assert.equal(bobRow.status, 'active');
  const bobMe = await makeRequest(app, 'GET', '/v1/auth/me', { token: bobSession.token });
  assert.equal(bobMe.status, 200);

  const meAfter = await makeRequest(app, 'GET', '/v1/auth/me', { token: token1 });
  assert.equal(meAfter.status, 401);
  const secondAfter = await makeRequest(app, 'GET', '/v1/auth/me', { token: token2 });
  assert.equal(secondAfter.status, 401);
  const loginAfter = await loginRequest(app, { key: uuidv7() });
  assert.equal(loginAfter.status, 401);

  const account = await db
    .prepare('SELECT * FROM accounts WHERE id = ?')
    .bind(accountId)
    .first();
  assert.equal(account.status, 'deleted');
  assert.equal(account.deleted_at, T0);
  assert.equal(account.updated_at, T0);
  assert.equal(account.password_hash, null);
  assert.equal(account.avatar_url, null);
  assert.equal(account.avatar_storage_key, null);
  assert.equal(account.bio, '');
  assert.equal(account.status_message, '');

  const identities = await db
    .prepare('SELECT COUNT(*) AS n FROM oauth_identities WHERE account_id = ?')
    .bind(accountId)
    .first();
  assert.equal(identities.n, 0);
  const sessions = await db
    .prepare('SELECT COUNT(*) AS n FROM sessions WHERE account_id = ?')
    .bind(accountId)
    .first();
  assert.equal(sessions.n, 0);

  const audit = await db.prepare("SELECT * FROM audit_logs WHERE action = 'account.delete'").first();
  assert.equal(audit.result, 'success');
  assert.equal(audit.target_type, 'account');
  assert.equal(audit.target_id, accountId);
  assert.ok(!JSON.stringify(audit).includes(P1));
});

test('all authenticated account endpoints reject missing or invalid credentials with 401', async () => {
  const { app } = makeApp();
  const endpoints = [
    ['GET', '/v1/auth/me'],
    ['POST', '/v1/auth/logout'],
    ['POST', '/v1/auth/sessions/refresh'],
    ['GET', '/v1/auth/sessions'],
    ['DELETE', `/v1/auth/sessions/${uuidv7()}`],
    ['PATCH', '/v1/auth/password'],
    ['DELETE', '/v1/account'],
  ];
  for (const [method, path] of endpoints) {
    const missing = await makeRequest(app, method, path);
    assert.equal(missing.status, 401, `${method} ${path} should require auth`);
    assert.equal((await readJson(missing)).error.code, 'unauthorized');

    const invalid = await makeRequest(app, method, path, { token: 'invalid-token-0123456789abcdef' });
    assert.equal(invalid.status, 401, `${method} ${path} should reject invalid token`);
    assert.equal((await readJson(invalid)).error.code, 'unauthorized');
  }

  const malformed = await makeRequest(app, 'GET', '/v1/auth/me', {
    headers: { Authorization: 'Basic dXNlcjpwYXNz' },
  });
  assert.equal(malformed.status, 401);
  assert.equal((await readJson(malformed)).error.code, 'unauthorized');
});
