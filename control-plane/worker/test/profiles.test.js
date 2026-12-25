// Tests for the user profile domain routes (B-03).
// Exercises the real migration schema (incl. 0004 account profile columns) via
// the in-memory D1 harness.

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import { registerAccountRoutes } from '../src/routes/accounts.js';
import { registerProfileRoutes } from '../src/routes/profiles.js';
import { uuidv7, isUuid7 } from '../src/auth/tokens.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';
const PROFILE_KEYS = ['userId', 'displayName', 'avatarUrl', 'bio', 'statusMessage', 'version', 'updatedAt'];

function assertKeys(object, expected) {
  assert.deepEqual(Object.keys(object).sort(), [...expected].sort());
}

function makeApp(overrides = {}) {
  const db = overrides.db ?? createMemoryD1();
  const clock = overrides.clock ?? createClock(T0);
  const app = createApp({
    db,
    now: clock.now,
    registerRoutes: (router, deps) => {
      registerAccountRoutes(router, deps);
      registerProfileRoutes(router, deps);
    },
  });
  return { app, db, clock };
}

async function setupUser(db, overrides = {}) {
  const accountId = await seedAccount(db, {
    username: overrides.username ?? 'alice_01',
    displayName: overrides.displayName ?? 'Alice',
    email: overrides.email ?? 'alice@example.com',
    passwordHash: overrides.passwordHash ?? `pbkdf2-sha256$100000$${'a'.repeat(22)}$${'b'.repeat(43)}`,
    now: T0,
  });
  const session = await seedSession(db, accountId, { now: T0 });
  return { accountId, session };
}

function patchProfile(app, token, body, headers = {}) {
  return makeRequest(app, 'PATCH', '/v1/users/me/profile', { token, body, headers });
}

test('GET /v1/users/me/profile returns only UserProfile fields with schema defaults', async () => {
  const { app, db, clock } = makeApp();
  const { accountId, session } = await setupUser(db);

  const response = await makeRequest(app, 'GET', '/v1/users/me/profile', { token: session.token });
  assert.equal(response.status, 200);
  const body = await readJson(response);
  assertKeys(body, PROFILE_KEYS);
  assert.equal(body.userId, accountId);
  assert.ok(isUuid7(body.userId));
  assert.equal(body.displayName, 'Alice');
  assert.equal(body.avatarUrl, null);
  assert.equal(body.bio, '');
  assert.equal(body.statusMessage, '');
  assert.equal(body.version, 1);
  assert.equal(body.updatedAt, T0);

  const raw = JSON.stringify(body);
  assert.ok(!raw.includes('alice@example.com'), 'must not leak email');
  assert.ok(!raw.includes('pbkdf2'), 'must not leak password hash');
  assert.ok(!raw.includes('username'));
  assert.ok(!raw.includes('platformRole'));

  const unauth = await makeRequest(app, 'GET', '/v1/users/me/profile');
  assert.equal(unauth.status, 401);
  assert.equal((await readJson(unauth)).error.code, 'unauthorized');

  const revoked = await seedSession(db, accountId, { now: T0, revoked: true });
  const revokedRes = await makeRequest(app, 'GET', '/v1/users/me/profile', { token: revoked.token });
  assert.equal(revokedRes.status, 401);
  assert.equal((await readJson(revokedRes)).error.code, 'unauthorized');

  const shortLived = await seedSession(db, accountId, { now: T0, ttlSeconds: 3600 });
  clock.advance(3601);
  const expired = await makeRequest(app, 'GET', '/v1/users/me/profile', { token: shortLived.token });
  assert.equal(expired.status, 401);
  assert.equal((await readJson(expired)).error.code, 'expired');
});

test('PATCH /v1/users/me/profile updates allowed fields, bumps version and updatedAt', async () => {
  const { app, db, clock } = makeApp();
  const { accountId, session } = await setupUser(db);
  clock.advance(5);

  const response = await patchProfile(app, session.token, {
    displayName: 'Alice Updated',
    avatarUrl: 'https://cdn.example.com/avatars/alice.webp',
    bio: 'Voice community owner',
    statusMessage: 'Online',
    expectedVersion: 1,
  });
  assert.equal(response.status, 200);
  const body = await readJson(response);
  assertKeys(body, PROFILE_KEYS);
  assert.equal(body.userId, accountId);
  assert.equal(body.displayName, 'Alice Updated');
  assert.equal(body.avatarUrl, 'https://cdn.example.com/avatars/alice.webp');
  assert.equal(body.bio, 'Voice community owner');
  assert.equal(body.statusMessage, 'Online');
  assert.equal(body.version, 2);
  assert.equal(body.updatedAt, '2026-12-25T08:00:05.000Z');

  const row = await db
    .prepare('SELECT display_name, avatar_url, bio, status_message, profile_version, updated_at FROM accounts WHERE id = ?')
    .bind(accountId)
    .first();
  assert.equal(row.display_name, 'Alice Updated');
  assert.equal(row.avatar_url, 'https://cdn.example.com/avatars/alice.webp');
  assert.equal(row.bio, 'Voice community owner');
  assert.equal(row.status_message, 'Online');
  assert.equal(row.profile_version, 2);
  assert.equal(row.updated_at, '2026-12-25T08:00:05.000Z');

  const fetched = await makeRequest(app, 'GET', '/v1/users/me/profile', { token: session.token });
  assert.deepEqual(await readJson(fetched), body);

  // Partial update leaves unspecified fields untouched.
  clock.advance(5);
  const partial = await patchProfile(app, session.token, { bio: 'new bio', expectedVersion: 2 });
  assert.equal(partial.status, 200);
  const partialBody = await readJson(partial);
  assertKeys(partialBody, PROFILE_KEYS);
  assert.equal(partialBody.displayName, 'Alice Updated');
  assert.equal(partialBody.avatarUrl, 'https://cdn.example.com/avatars/alice.webp');
  assert.equal(partialBody.statusMessage, 'Online');
  assert.equal(partialBody.bio, 'new bio');
  assert.equal(partialBody.version, 3);
  assert.equal(partialBody.updatedAt, '2026-12-25T08:00:10.000Z');

  // Explicit null avatarUrl and empty statusMessage clear those fields.
  const cleared = await patchProfile(app, session.token, {
    avatarUrl: null,
    statusMessage: '',
    expectedVersion: 3,
  });
  assert.equal(cleared.status, 200);
  const clearedBody = await readJson(cleared);
  assert.equal(clearedBody.avatarUrl, null);
  assert.equal(clearedBody.statusMessage, '');
  assert.equal(clearedBody.bio, 'new bio');
  assert.equal(clearedBody.version, 4);
});

test('PATCH /v1/users/me/profile returns 412 precondition_failed when expectedVersion is stale', async () => {
  const { app, db, clock } = makeApp();
  const { accountId, session } = await setupUser(db);

  const stale = await patchProfile(app, session.token, {
    displayName: 'Should Not Apply',
    expectedVersion: 2,
  });
  assert.equal(stale.status, 412);
  const staleBody = await readJson(stale);
  assert.equal(staleBody.error.code, 'precondition_failed');
  assert.equal(staleBody.error.details.currentVersion, 1);
  assert.equal(staleBody.error.requestId, stale.headers.get('X-Request-Id'));

  let row = await db
    .prepare('SELECT display_name, profile_version FROM accounts WHERE id = ?')
    .bind(accountId)
    .first();
  assert.equal(row.display_name, 'Alice');
  assert.equal(row.profile_version, 1);

  const ok = await patchProfile(app, session.token, { displayName: 'Alice v2', expectedVersion: 1 });
  assert.equal(ok.status, 200);
  assert.equal((await readJson(ok)).version, 2);

  // Reusing version 1 after it has moved on conflicts again.
  const conflict = await patchProfile(app, session.token, { displayName: 'Again', expectedVersion: 1 });
  assert.equal(conflict.status, 412);
  const conflictBody = await readJson(conflict);
  assert.equal(conflictBody.error.code, 'precondition_failed');
  assert.equal(conflictBody.error.details.currentVersion, 2);

  row = await db
    .prepare('SELECT display_name, profile_version FROM accounts WHERE id = ?')
    .bind(accountId)
    .first();
  assert.equal(row.display_name, 'Alice v2');
  assert.equal(row.profile_version, 2);
  void clock;
});

test('PATCH /v1/users/me/profile validates the If-Match header against the current version', async () => {
  const { app, db } = makeApp();
  const { accountId, session } = await setupUser(db);

  const matching = await patchProfile(
    app,
    session.token,
    { bio: 'v2 bio', expectedVersion: 1 },
    { 'If-Match': '1' },
  );
  assert.equal(matching.status, 200);
  assert.equal((await readJson(matching)).version, 2);

  // If-Match lags behind the stored version.
  const staleIfMatch = await patchProfile(
    app,
    session.token,
    { bio: 'should not apply', expectedVersion: 2 },
    { 'If-Match': '1' },
  );
  assert.equal(staleIfMatch.status, 412);
  const staleBody = await readJson(staleIfMatch);
  assert.equal(staleBody.error.code, 'precondition_failed');
  assert.equal(staleBody.error.details.currentVersion, 2);

  // If-Match ahead of the stored version.
  const aheadIfMatch = await patchProfile(
    app,
    session.token,
    { bio: 'should not apply', expectedVersion: 2 },
    { 'If-Match': '3' },
  );
  assert.equal(aheadIfMatch.status, 412);
  assert.equal((await readJson(aheadIfMatch)).error.code, 'precondition_failed');

  const consistent = await patchProfile(
    app,
    session.token,
    { bio: 'v3 bio', expectedVersion: 2 },
    { 'If-Match': '2' },
  );
  assert.equal(consistent.status, 200);
  const consistentBody = await readJson(consistent);
  assert.equal(consistentBody.bio, 'v3 bio');
  assert.equal(consistentBody.version, 3);

  const malformed = await patchProfile(
    app,
    session.token,
    { bio: 'x', expectedVersion: 3 },
    { 'If-Match': 'abc' },
  );
  assert.equal(malformed.status, 400);
  const malformedBody = await readJson(malformed);
  assert.equal(malformedBody.error.code, 'validation_error');
  assert.equal(malformedBody.error.details.field, 'header.If-Match');

  const empty = await patchProfile(
    app,
    session.token,
    { bio: 'x', expectedVersion: 3 },
    { 'If-Match': '' },
  );
  assert.equal(empty.status, 400);
  assert.equal((await readJson(empty)).error.code, 'validation_error');

  const row = await db
    .prepare('SELECT bio, profile_version FROM accounts WHERE id = ?')
    .bind(accountId)
    .first();
  assert.equal(row.bio, 'v3 bio');
  assert.equal(row.profile_version, 3);
});

test('PATCH /v1/users/me/profile rejects invalid payloads with validation errors', async () => {
  const { app, db } = makeApp();
  const { accountId, session } = await setupUser(db);

  const cases = [
    [{ bio: 'x' }, 'body.expectedVersion'],
    [{ expectedVersion: 0 }, 'body.expectedVersion'],
    [{ expectedVersion: '1' }, 'body.expectedVersion'],
    [{ expectedVersion: 1.5 }, 'body.expectedVersion'],
    [{ expectedVersion: 1, displayName: '' }, 'body.displayName'],
    [{ expectedVersion: 1, displayName: 'x'.repeat(65) }, 'body.displayName'],
    [{ expectedVersion: 1, bio: 'x'.repeat(281) }, 'body.bio'],
    [{ expectedVersion: 1, bio: 123 }, 'body.bio'],
    [{ expectedVersion: 1, statusMessage: 'x'.repeat(121) }, 'body.statusMessage'],
    [{ expectedVersion: 1, avatarUrl: 'http://example.com/a.png' }, 'body.avatarUrl'],
    [{ expectedVersion: 1, avatarUrl: `https://example.com/${'a'.repeat(600)}` }, 'body.avatarUrl'],
    [{ expectedVersion: 1, avatarUrl: 42 }, 'body.avatarUrl'],
    [{ expectedVersion: 1, email: 'new@example.com' }, 'body.email'],
  ];
  for (const [body, field] of cases) {
    const response = await patchProfile(app, session.token, body);
    assert.equal(response.status, 400, `expected 400 for ${JSON.stringify(body)}`);
    const errorBody = await readJson(response);
    assert.equal(errorBody.error.code, 'validation_error');
    assert.equal(errorBody.error.details.field, field);
  }

  const arrayBody = await makeRequest(app, 'PATCH', '/v1/users/me/profile', {
    token: session.token,
    rawBody: '[]',
    headers: { 'Content-Type': 'application/json' },
  });
  assert.equal(arrayBody.status, 400);
  assert.equal((await readJson(arrayBody)).error.code, 'validation_error');

  const invalidJson = await makeRequest(app, 'PATCH', '/v1/users/me/profile', {
    token: session.token,
    rawBody: '{not-json',
    headers: { 'Content-Type': 'application/json' },
  });
  assert.equal(invalidJson.status, 400);
  assert.equal((await readJson(invalidJson)).error.code, 'bad_request');

  const row = await db
    .prepare('SELECT display_name, avatar_url, bio, status_message, profile_version FROM accounts WHERE id = ?')
    .bind(accountId)
    .first();
  assert.equal(row.display_name, 'Alice');
  assert.equal(row.avatar_url, null);
  assert.equal(row.bio, '');
  assert.equal(row.status_message, '');
  assert.equal(row.profile_version, 1);
});

test('GET /v1/users/{userId}/profile returns only public profile fields for active users', async () => {
  const { app, db } = makeApp();
  const alice = await setupUser(db, { email: 'alice@example.com' });
  const bobId = await seedAccount(db, { username: 'bob_02', displayName: 'Bob', now: T0 });
  const bobSession = await seedSession(db, bobId, { now: T0 });

  await db
    .prepare(
      `UPDATE accounts SET avatar_url = ?, bio = ?, status_message = ?, profile_version = 3 WHERE id = ?`,
    )
    .bind('https://cdn.example.com/a.png', 'Voice community owner', 'Online', alice.accountId)
    .run();

  const response = await makeRequest(app, 'GET', `/v1/users/${alice.accountId}/profile`, {
    token: bobSession.token,
  });
  assert.equal(response.status, 200);
  const body = await readJson(response);
  assertKeys(body, PROFILE_KEYS);
  assert.equal(body.userId, alice.accountId);
  assert.equal(body.displayName, 'Alice');
  assert.equal(body.avatarUrl, 'https://cdn.example.com/a.png');
  assert.equal(body.bio, 'Voice community owner');
  assert.equal(body.statusMessage, 'Online');
  assert.equal(body.version, 3);
  assert.equal(body.updatedAt, T0);

  const raw = JSON.stringify(body);
  for (const secret of ['alice@example.com', 'pbkdf2', 'password', 'username', 'accountStatus', 'platformRole', 'alice_01']) {
    assert.ok(!raw.includes(secret), `public profile must not leak ${secret}`);
  }

  // Own profile is readable through the public endpoint too.
  const own = await makeRequest(app, 'GET', `/v1/users/${alice.accountId}/profile`, {
    token: alice.session.token,
  });
  assert.equal(own.status, 200);
  assert.deepEqual(await readJson(own), body);

  const unauth = await makeRequest(app, 'GET', `/v1/users/${alice.accountId}/profile`);
  assert.equal(unauth.status, 401);
  assert.equal((await readJson(unauth)).error.code, 'unauthorized');

  const unknown = await makeRequest(app, 'GET', `/v1/users/${uuidv7()}/profile`, {
    token: bobSession.token,
  });
  assert.equal(unknown.status, 404);
  assert.equal((await readJson(unknown)).error.code, 'not_found');

  const invalidId = await makeRequest(app, 'GET', '/v1/users/not-a-uuid/profile', {
    token: bobSession.token,
  });
  assert.equal(invalidId.status, 400);
  const invalidBody = await readJson(invalidId);
  assert.equal(invalidBody.error.code, 'validation_error');
  assert.equal(invalidBody.error.details.field, 'path.userId');

  const deletedId = await seedAccount(db, { username: 'deleted_1', now: T0 });
  await db
    .prepare("UPDATE accounts SET status = 'deleted', deleted_at = ? WHERE id = ?")
    .bind(T0, deletedId)
    .run();
  const deleted = await makeRequest(app, 'GET', `/v1/users/${deletedId}/profile`, {
    token: bobSession.token,
  });
  assert.equal(deleted.status, 404);
  assert.equal((await readJson(deleted)).error.code, 'not_found');

  const suspendedId = await seedAccount(db, { username: 'suspended_1', status: 'suspended', now: T0 });
  const suspended = await makeRequest(app, 'GET', `/v1/users/${suspendedId}/profile`, {
    token: bobSession.token,
  });
  assert.equal(suspended.status, 403);
  assert.equal((await readJson(suspended)).error.code, 'forbidden');
});

test('profile routes require authentication and stay in sync with account registration', async () => {
  const { app, db } = makeApp();

  const unauthPatch = await makeRequest(app, 'PATCH', '/v1/users/me/profile', {
    body: { expectedVersion: 1, bio: 'x' },
  });
  assert.equal(unauthPatch.status, 401);
  assert.equal((await readJson(unauthPatch)).error.code, 'unauthorized');

  const invalidToken = await makeRequest(app, 'GET', '/v1/users/me/profile', {
    token: 'invalid-token-0123456789abcdef',
  });
  assert.equal(invalidToken.status, 401);
  assert.equal((await readJson(invalidToken)).error.code, 'unauthorized');

  // Register through the account domain, then read/update the profile.
  const registeredRes = await makeRequest(app, 'POST', '/v1/auth/register', {
    body: { username: 'carol_03', displayName: 'Carol', password: 'correct-horse-battery' },
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(registeredRes.status, 201);
  const registered = await readJson(registeredRes);
  const token = registered.sessionToken;

  const profileRes = await makeRequest(app, 'GET', '/v1/users/me/profile', { token });
  assert.equal(profileRes.status, 200);
  const profile = await readJson(profileRes);
  assertKeys(profile, PROFILE_KEYS);
  assert.equal(profile.userId, registered.user.userId);
  assert.equal(profile.displayName, 'Carol');
  assert.equal(profile.version, 1);
  assert.equal(profile.bio, '');

  const updated = await patchProfile(app, token, {
    displayName: 'Carol Renamed',
    statusMessage: 'Away',
    expectedVersion: 1,
  });
  assert.equal(updated.status, 200);
  const updatedBody = await readJson(updated);
  assert.equal(updatedBody.displayName, 'Carol Renamed');
  assert.equal(updatedBody.version, 2);

  // display_name is shared with the User resource.
  const me = await makeRequest(app, 'GET', '/v1/auth/me', { token });
  assert.equal(me.status, 200);
  const meBody = await readJson(me);
  assert.equal(meBody.displayName, 'Carol Renamed');
  assert.equal(meBody.updatedAt, updatedBody.updatedAt);

  const row = await db
    .prepare('SELECT display_name, status_message, profile_version FROM accounts WHERE id = ?')
    .bind(registered.user.userId)
    .first();
  assert.equal(row.display_name, 'Carol Renamed');
  assert.equal(row.status_message, 'Away');
  assert.equal(row.profile_version, 2);
});
