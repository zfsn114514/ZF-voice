// Tests for shared auth helpers (sessions, server roles, host/enrollment
// tokens, audit logs) using the real D1 schema via the memory harness.

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import { resolveSession, requireServerMember, requireHostToken, requireEnrollmentToken, issueHostToken, issueEnrollmentToken, createSessionRecord, ROLE_RANK } from '../src/auth/sessions.js';
import { sha256Hex, uuidv7, randomToken } from '../src/auth/tokens.js';
import { writeAuditLog } from '../src/audit.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';

function registerProbeRoutes(router) {
  router.get('/v1/test/session', async (ctx) => {
    const session = await resolveSession(ctx);
    return ctx.json({ accountId: session.accountId, sessionId: session.sessionId });
  });

  router.get('/v1/test/server/:serverId/member', async (ctx) => {
    const { membership, server } = await requireServerMember(ctx, ctx.params.serverId, {
      roles: ['owner', 'admin'],
    });
    return ctx.json({ role: membership.role, serverId: server.id });
  });

  router.post('/v1/test/host/:serverId', async (ctx) => {
    const host = await requireHostToken(ctx, ctx.params.serverId);
    return ctx.json({ serverId: host.server.id });
  });

  router.post('/v1/test/enroll', async (ctx) => {
    const enrollment = await requireEnrollmentToken(ctx);
    return ctx.json({ serverId: enrollment.server_id });
  });
}

async function seedServer(db, ownerAccountId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  await db
    .prepare(
      `INSERT INTO servers (id, owner_account_id, name, secret_hash, status, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'active', ?, ?)`,
    )
    .bind(id, ownerAccountId, overrides.name ?? 'Test Server', overrides.secretHash ?? 'a'.repeat(64), T0, T0)
    .run();
  await db
    .prepare(
      `INSERT INTO server_memberships (id, server_id, account_id, role, status, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'active', ?, ?)`,
    )
    .bind(uuidv7(), id, ownerAccountId, overrides.role ?? 'owner', T0, T0)
    .run();
  return id;
}

test('resolveSession accepts valid tokens and rejects malformed, revoked and expired ones', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const accountId = await seedAccount(db, { now: T0 });
  const { token } = await seedSession(db, accountId, { now: T0, ttlSeconds: 3600 });
  const app = createApp({ db, now: clock.now, registerRoutes: registerProbeRoutes });

  const ok = await makeRequest(app, 'GET', '/v1/test/session', { token });
  assert.equal(ok.status, 200);
  assert.equal((await readJson(ok)).accountId, accountId);

  const missing = await makeRequest(app, 'GET', '/v1/test/session');
  assert.equal(missing.status, 401);
  assert.equal((await readJson(missing)).error.code, 'unauthorized');

  const garbage = await makeRequest(app, 'GET', '/v1/test/session', { token: randomToken() });
  assert.equal(garbage.status, 401);

  const malformed = await makeRequest(app, 'GET', '/v1/test/session', {
    headers: { Authorization: 'Basic dXNlcjpwYXNz' },
  });
  assert.equal(malformed.status, 401);
  assert.equal((await readJson(malformed)).error.code, 'unauthorized');

  // Expired session -> 401 expired.
  clock.advance(3601);
  const expired = await makeRequest(app, 'GET', '/v1/test/session', { token });
  assert.equal(expired.status, 401);
  assert.equal((await readJson(expired)).error.code, 'expired');
});

test('revoked session and suspended account cannot authenticate', async () => {
  const db = createMemoryD1();
  const accountId = await seedAccount(db, { now: T0 });
  const { token } = await seedSession(db, accountId, { now: T0, revoked: true });
  const app = createApp({ db, now: createClock(T0).now, registerRoutes: registerProbeRoutes });

  const revoked = await makeRequest(app, 'GET', '/v1/test/session', { token });
  assert.equal(revoked.status, 401);
  assert.equal((await readJson(revoked)).error.code, 'unauthorized');

  const suspendedId = await seedAccount(db, { now: T0, status: 'suspended' });
  const live = await seedSession(db, suspendedId, { now: T0 });
  const suspended = await makeRequest(app, 'GET', '/v1/test/session', { token: live.token });
  assert.equal(suspended.status, 403);
  assert.equal((await readJson(suspended)).error.code, 'forbidden');
});

test('createSessionRecord stores only the token hash', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const accountId = await seedAccount(db, { now: T0 });
  const ctx = {
    db,
    now: clock.now,
  };
  const session = await createSessionRecord(ctx, accountId, { rememberMe: true });
  assert.equal(session.token.length >= 40, true);
  const row = await db.prepare('SELECT token_hash, remember_me FROM sessions WHERE id = ?').bind(session.sessionId).first();
  assert.equal(row.token_hash, await sha256Hex(session.token));
  assert.notEqual(row.token_hash, session.token);
  assert.equal(row.remember_me, 1);
});

test('server role checks are server-scoped and reject non-members and wrong roles', async () => {
  const db = createMemoryD1();
  const ownerId = await seedAccount(db, { now: T0 });
  const otherId = await seedAccount(db, { now: T0 });
  const serverId = await seedServer(db, ownerId);
  const ownerSession = await seedSession(db, ownerId, { now: T0 });
  const otherSession = await seedSession(db, otherId, { now: T0 });
  const app = createApp({ db, now: createClock(T0).now, registerRoutes: registerProbeRoutes });

  const ownerOk = await makeRequest(app, 'GET', `/v1/test/server/${serverId}/member`, { token: ownerSession.token });
  assert.equal(ownerOk.status, 200);
  assert.equal((await readJson(ownerOk)).role, 'owner');

  const outsider = await makeRequest(app, 'GET', `/v1/test/server/${serverId}/member`, { token: otherSession.token });
  assert.equal(outsider.status, 403);
  assert.equal((await readJson(outsider)).error.code, 'forbidden');

  // A regular member cannot pass the owner/admin-only check.
  await db
    .prepare(
      `INSERT INTO server_memberships (id, server_id, account_id, role, status, created_at, updated_at)
       VALUES (?, ?, ?, 'member', 'active', ?, ?)`,
    )
    .bind(uuidv7(), serverId, otherId, T0, T0)
    .run();
  const memberDenied = await makeRequest(app, 'GET', `/v1/test/server/${serverId}/member`, { token: otherSession.token });
  assert.equal(memberDenied.status, 403);

  // Unknown server -> 404 not_found even for authenticated users.
  const unknown = await makeRequest(app, 'GET', `/v1/test/server/${uuidv7()}/member`, { token: ownerSession.token });
  assert.equal(unknown.status, 404);
  assert.equal((await readJson(unknown)).error.code, 'not_found');
});

test('banned membership and banned_until_at in the future are rejected', async () => {
  const db = createMemoryD1();
  const ownerId = await seedAccount(db, { now: T0 });
  const memberId = await seedAccount(db, { now: T0 });
  const serverId = await seedServer(db, ownerId);
  await db
    .prepare(
      `INSERT INTO server_memberships (id, server_id, account_id, role, status, banned_until_at, created_at, updated_at)
       VALUES (?, ?, ?, 'member', 'active', ?, ?, ?)`,
    )
    .bind(uuidv7(), serverId, memberId, '2027-01-01T00:00:00.000Z', T0, T0)
    .run();
  const session = await seedSession(db, memberId, { now: T0 });
  const app = createApp({ db, now: createClock(T0).now, registerRoutes: registerProbeRoutes });
  const response = await makeRequest(app, 'GET', `/v1/test/server/${serverId}/member`, { token: session.token });
  assert.equal(response.status, 403);
});

test('host tokens are bound to one server, revocable and expire', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const ownerId = await seedAccount(db, { now: T0 });
  const serverA = await seedServer(db, ownerId, { name: 'Server A' });
  const serverB = await seedServer(db, await seedAccount(db, { now: T0 }), { name: 'Server B' });
  const ctx = { db, now: clock.now };
  const hostA = await issueHostToken(ctx, serverA);
  const app = createApp({ db, now: clock.now, registerRoutes: registerProbeRoutes });

  const ok = await makeRequest(app, 'POST', `/v1/test/host/${serverA}`, { token: hostA.token });
  assert.equal(ok.status, 200);

  // Same token cannot be used against another server.
  const crossServer = await makeRequest(app, 'POST', `/v1/test/host/${serverB}`, { token: hostA.token });
  assert.equal(crossServer.status, 401);

  await db.prepare("UPDATE host_tokens SET status = 'revoked' WHERE id = ?").bind(hostA.id).run();
  const revoked = await makeRequest(app, 'POST', `/v1/test/host/${serverA}`, { token: hostA.token });
  assert.equal(revoked.status, 401);

  const expiring = await issueHostToken(ctx, serverA, { expiresAt: '2026-12-25T08:10:00.000Z' });
  clock.advance(601);
  const expired = await makeRequest(app, 'POST', `/v1/test/host/${serverA}`, { token: expiring.token });
  assert.equal(expired.status, 401);
  assert.equal((await readJson(expired)).error.code, 'expired');
});

test('enrollment tokens are single-use and expire', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const ownerId = await seedAccount(db, { now: T0 });
  const serverId = await seedServer(db, ownerId);
  const ctx = { db, now: clock.now };
  const app = createApp({ db, now: clock.now, registerRoutes: registerProbeRoutes });

  const enrollment = await issueEnrollmentToken(ctx, serverId, { ttlSeconds: 600 });
  const first = await makeRequest(app, 'POST', '/v1/test/enroll', { token: enrollment.token });
  assert.equal(first.status, 200);
  assert.equal((await readJson(first)).serverId, serverId);

  await db
    .prepare('UPDATE server_enrollment_tokens SET consumed_at = ? WHERE token_hash = ?')
    .bind(T0, enrollment.tokenHash)
    .run();
  const reused = await makeRequest(app, 'POST', '/v1/test/enroll', { token: enrollment.token });
  assert.equal(reused.status, 409);
  assert.equal((await readJson(reused)).error.code, 'conflict');

  const expiring = await issueEnrollmentToken(ctx, serverId, { ttlSeconds: 600 });
  clock.advance(601);
  const expired = await makeRequest(app, 'POST', '/v1/test/enroll', { token: expiring.token });
  assert.equal(expired.status, 401);
  assert.equal((await readJson(expired)).error.code, 'expired');
});

test('writeAuditLog stores a redacted audit row and validates enum fields', async () => {
  const db = createMemoryD1();
  const accountId = await seedAccount(db, { now: T0 });
  const ctx = { db, now: createClock(T0).now };
  const id = await writeAuditLog(ctx, {
    actorAccountId: accountId,
    actor: { accountId, role: 'owner' },
    action: 'channel.create',
    targetType: 'channel',
    targetId: uuidv7(),
    result: 'success',
    details: { name: 'general' },
  });
  const row = await db.prepare('SELECT action, actor_snapshot, result FROM audit_logs WHERE id = ?').bind(id).first();
  assert.equal(row.action, 'channel.create');
  assert.equal(row.result, 'success');
  assert.deepEqual(JSON.parse(row.actor_snapshot), { accountId, role: 'owner' });

  await assert.rejects(
    () => writeAuditLog(ctx, { actor: {}, action: 'x', targetType: 'not_a_type', targetId: '1' }),
    TypeError,
  );
  assert.deepEqual(ROLE_RANK, { owner: 4, admin: 3, member: 2, guest: 1 });
});
