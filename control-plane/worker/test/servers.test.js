// Server domain tests: discovery, creation/enrollment, heartbeat, host-token
// rotation, member listing/roles/kick and persistent bans/mutes.
// Routes are mounted directly through createApp({ registerRoutes }) so this
// suite is independent from the parallel domain modules.

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import { registerServerRoutes } from '../src/routes/servers.js';
import { sha256Hex, uuidv7 } from '../src/auth/tokens.js';
import { isUuid7 } from '../src/http/validate.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';

const SERVER_KEYS = [
  'createdAt',
  'description',
  'discoveryVisible',
  'iceServers',
  'lastHeartbeatAt',
  'limits',
  'livekitUrl',
  'name',
  'onlineUserCount',
  'ownerId',
  'region',
  'serverId',
  'status',
  'updatedAt',
].sort();

const LIMIT_KEYS = [
  'maxChannels',
  'maxConcurrentUsers',
  'maxDownloadBytesPerUser',
  'maxLivestreams',
  'maxUploadBytesPerUser',
].sort();

const MEMBER_KEYS = ['bannedUntil', 'joinedAt', 'mutedUntil', 'nickname', 'role', 'serverId', 'userId'].sort();

const MODERATION_KEYS = [
  'action',
  'createdAt',
  'createdBy',
  'expiresAt',
  'reason',
  'recordId',
  'serverId',
  'userId',
].sort();

function setup() {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createApp({ db, now: clock.now, registerRoutes: registerServerRoutes });
  return { db, clock, app };
}

function assertServerShape(server) {
  assert.deepEqual(Object.keys(server).sort(), SERVER_KEYS);
  assert.deepEqual(Object.keys(server.limits).sort(), LIMIT_KEYS);
  assert.match(server.livekitUrl, /^wss:\/\/[^\s]+$/);
  assert.ok(['online', 'offline'].includes(server.status));
  const serialized = JSON.stringify(server);
  for (const forbidden of [
    'secretHash',
    'secret_hash',
    'tokenHash',
    'token_hash',
    'hostToken',
    'enrollmentToken',
    'publicEndpoint',
    'public_endpoint',
    'lastAuthKeyHash',
  ]) {
    assert.ok(!serialized.includes(forbidden), `public server payload leaked ${forbidden}`);
  }
}

async function seedUser(ctx) {
  const accountId = await seedAccount(ctx.db);
  const session = await seedSession(ctx.db, accountId);
  return { accountId, token: session.token };
}

async function createServerViaApi(ctx, { name = 'Voice Server', advanceSeconds = 0 } = {}) {
  if (advanceSeconds) ctx.clock.advance(advanceSeconds);
  const ownerId = await seedAccount(ctx.db);
  const session = await seedSession(ctx.db, ownerId);
  const response = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    token: session.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { name, description: 'Self-hosted LiveKit', region: 'ap-east' },
  });
  assert.equal(response.status, 201, `server creation failed with ${response.status}`);
  const body = await readJson(response);
  return {
    ownerId,
    ownerToken: session.token,
    serverId: body.server.serverId,
    enrollmentToken: body.enrollmentToken,
    createBody: body,
  };
}

function enrollHost(ctx, enrollmentToken, { livekitUrl = 'wss://voice.example.com', key = uuidv7(), body } = {}) {
  return makeRequest(ctx.app, 'POST', '/v1/servers/register', {
    token: enrollmentToken,
    headers: { 'Idempotency-Key': key },
    body: body ?? { livekitUrl },
  });
}

function heartbeatRequest(ctx, serverId, hostToken, body) {
  return makeRequest(ctx.app, 'POST', `/v1/servers/${serverId}/heartbeat`, {
    token: hostToken,
    body: body ?? { livekitHealthy: true, serverTime: ctx.clock.now().toISOString() },
  });
}

async function addMember(ctx, serverId, { role = 'member', status = 'active', nickname = null } = {}) {
  const accountId = await seedAccount(ctx.db);
  const session = await seedSession(ctx.db, accountId);
  const now = ctx.clock.now().toISOString();
  await ctx.db
    .prepare(
      `INSERT INTO server_memberships (id, server_id, account_id, role, status, nickname, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(uuidv7(ctx.clock.now().getTime()), serverId, accountId, role, status, nickname, now, now)
    .run();
  return { accountId, token: session.token };
}

// ---------------------------------------------------------------------------
// Discovery
// ---------------------------------------------------------------------------

test('GET /v1/servers lists only discoverable online servers with pagination and no secrets', async () => {
  const ctx = setup();

  const a = await createServerViaApi(ctx, { name: 'Alpha Server' });
  const aHost = await readJson(await enrollHost(ctx, a.enrollmentToken));
  let res = await heartbeatRequest(ctx, a.serverId, aHost.hostToken, {
    livekitHealthy: true,
    serverTime: T0,
    onlineUsers: 3,
  });
  assert.equal(res.status, 200);

  const b = await createServerViaApi(ctx, { name: 'Bravo Server', advanceSeconds: 1 });
  const bHost = await readJson(await enrollHost(ctx, b.enrollmentToken, { livekitUrl: 'wss://bravo.example.com' }));
  res = await heartbeatRequest(ctx, b.serverId, bHost.hostToken);
  assert.equal(res.status, 200);

  // Discoverable but hidden -> excluded from directory and direct GET.
  const hidden = await createServerViaApi(ctx, { name: 'Hidden Server', advanceSeconds: 1 });
  const hiddenHost = await readJson(await enrollHost(ctx, hidden.enrollmentToken));
  assert.equal((await heartbeatRequest(ctx, hidden.serverId, hiddenHost.hostToken)).status, 200);
  res = await makeRequest(ctx.app, 'PATCH', `/v1/servers/${hidden.serverId}`, {
    token: hidden.ownerToken,
    body: { discoveryVisible: false },
  });
  assert.equal(res.status, 200);

  // Enrolled but never heartbeat -> offline -> excluded from directory.
  const offline = await createServerViaApi(ctx, { name: 'Offline Server', advanceSeconds: 1 });
  await enrollHost(ctx, offline.enrollmentToken);

  res = await makeRequest(ctx.app, 'GET', '/v1/servers');
  assert.equal(res.status, 200);
  const page = await readJson(res);
  assert.equal(page.hasMore, false);
  assert.equal(page.nextCursor, null);
  assert.deepEqual(
    page.items.map((s) => s.serverId),
    [b.serverId, a.serverId],
  );
  for (const item of page.items) assertServerShape(item);

  const alpha = page.items.find((s) => s.serverId === a.serverId);
  assert.equal(alpha.status, 'online');
  assert.equal(alpha.ownerId, a.ownerId);
  assert.equal(alpha.name, 'Alpha Server');
  assert.equal(alpha.description, 'Self-hosted LiveKit');
  assert.equal(alpha.region, 'ap-east');
  assert.equal(alpha.discoveryVisible, true);
  assert.equal(alpha.livekitUrl, 'wss://voice.example.com');
  assert.equal(alpha.onlineUserCount, 3);
  assert.equal(alpha.lastHeartbeatAt, T0);
  assert.equal(alpha.createdAt, T0);

  // Cursor pagination
  const page1 = await readJson(await makeRequest(ctx.app, 'GET', '/v1/servers?limit=1'));
  assert.equal(page1.items.length, 1);
  assert.equal(page1.items[0].serverId, b.serverId);
  assert.equal(page1.hasMore, true);
  assert.equal(typeof page1.nextCursor, 'string');

  const page2Res = await makeRequest(
    ctx.app,
    'GET',
    `/v1/servers?limit=1&cursor=${encodeURIComponent(page1.nextCursor)}`,
  );
  assert.equal(page2Res.status, 200);
  const page2 = await readJson(page2Res);
  assert.equal(page2.items.length, 1);
  assert.equal(page2.items[0].serverId, a.serverId);
  assert.equal(page2.hasMore, false);
  assert.equal(page2.nextCursor, null);

  // Invalid cursor / limit
  const badCursor = await makeRequest(ctx.app, 'GET', '/v1/servers?cursor=AAAA');
  assert.equal(badCursor.status, 400);
  assert.equal((await readJson(badCursor)).error.code, 'bad_request');
  const badLimit = await makeRequest(ctx.app, 'GET', '/v1/servers?limit=0');
  assert.equal(badLimit.status, 400);
  assert.equal((await readJson(badLimit)).error.code, 'validation_error');

  // Single server public metadata
  const single = await makeRequest(ctx.app, 'GET', `/v1/servers/${a.serverId}`);
  assert.equal(single.status, 200);
  assertServerShape(await readJson(single));

  const offlineSingle = await readJson(await makeRequest(ctx.app, 'GET', `/v1/servers/${offline.serverId}`));
  assert.equal(offlineSingle.status, 'offline');

  assert.equal((await makeRequest(ctx.app, 'GET', `/v1/servers/${hidden.serverId}`)).status, 404);
  assert.equal((await makeRequest(ctx.app, 'GET', `/v1/servers/${uuidv7()}`)).status, 404);
  const malformed = await makeRequest(ctx.app, 'GET', '/v1/servers/not-a-uuid');
  assert.equal(malformed.status, 400);
  assert.equal((await readJson(malformed)).error.code, 'validation_error');
});

// ---------------------------------------------------------------------------
// Creation
// ---------------------------------------------------------------------------

test('POST /v1/servers creates one server per account with idempotent replay and enrollment token', async () => {
  const ctx = setup();
  const ownerId = await seedAccount(ctx.db);
  const { token } = await seedSession(ctx.db, ownerId);
  const key = uuidv7();
  const payload = { name: 'Alice Voice', description: 'Self-hosted LiveKit', region: 'ap-east' };

  const first = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    token,
    headers: { 'Idempotency-Key': key },
    body: payload,
  });
  assert.equal(first.status, 201);
  const created = await readJson(first);
  assert.deepEqual(Object.keys(created).sort(), ['enrollmentExpiresAt', 'enrollmentToken', 'server']);
  assertServerShape(created.server);
  assert.equal(created.server.ownerId, ownerId);
  assert.equal(created.server.status, 'offline');
  assert.equal(created.server.discoveryVisible, true);
  assert.equal(created.server.onlineUserCount, 0);
  assert.equal(created.server.lastHeartbeatAt, null);
  assert.equal(created.server.limits.maxConcurrentUsers, 100);
  assert.equal(created.server.limits.maxChannels, 50);
  assert.equal(created.server.limits.maxLivestreams, 10);
  assert.equal(created.server.limits.maxUploadBytesPerUser, 5000000000);
  assert.equal(created.server.limits.maxDownloadBytesPerUser, 5000000000);
  assert.ok(created.enrollmentToken.length >= 16);
  assert.equal(created.enrollmentExpiresAt, '2026-12-25T08:15:00.000Z');

  // DB side effects: server, owner membership, initial heartbeat, hashed enrollment token.
  const serverRow = await ctx.db
    .prepare('SELECT * FROM servers WHERE id = ?')
    .bind(created.server.serverId)
    .first();
  assert.equal(serverRow.owner_account_id, ownerId);
  assert.equal(serverRow.status, 'active');
  assert.notEqual(serverRow.secret_hash, created.enrollmentToken);
  assert.equal(serverRow.secret_hash.length, 64);

  const membership = await ctx.db
    .prepare('SELECT * FROM server_memberships WHERE server_id = ?')
    .bind(created.server.serverId)
    .first();
  assert.equal(membership.account_id, ownerId);
  assert.equal(membership.role, 'owner');
  assert.equal(membership.status, 'active');

  const hb = await ctx.db
    .prepare('SELECT * FROM server_heartbeats WHERE server_id = ?')
    .bind(created.server.serverId)
    .first();
  assert.equal(hb.status, 'offline');
  assert.equal(hb.recovery_count, 0);

  const tokenRow = await ctx.db
    .prepare('SELECT * FROM server_enrollment_tokens WHERE server_id = ?')
    .bind(created.server.serverId)
    .first();
  assert.equal(tokenRow.token_hash, await sha256Hex(created.enrollmentToken));
  assert.equal(tokenRow.consumed_at, null);
  assert.equal(tokenRow.expires_at, '2026-12-25T08:15:00.000Z');

  // Same key + same payload replays the first response.
  const replay = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    token,
    headers: { 'Idempotency-Key': key },
    body: payload,
  });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), created);

  // Same key + different payload -> idempotency_conflict.
  const conflict = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    token,
    headers: { 'Idempotency-Key': key },
    body: { ...payload, name: 'Different Name' },
  });
  assert.equal(conflict.status, 409);
  assert.equal((await readJson(conflict)).error.code, 'idempotency_conflict');

  // New key, same account -> one server per account.
  const second = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { name: 'Second Server' },
  });
  assert.equal(second.status, 409);
  assert.equal((await readJson(second)).error.code, 'conflict');

  // Missing key / unauthenticated / unknown field.
  const missingKey = await makeRequest(ctx.app, 'POST', '/v1/servers', { token, body: { name: 'X Server' } });
  assert.equal(missingKey.status, 400);
  assert.equal((await readJson(missingKey)).error.code, 'bad_request');

  const unauthenticated = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    headers: { 'Idempotency-Key': uuidv7() },
    body: { name: 'X Server' },
  });
  assert.equal(unauthenticated.status, 401);

  const other = await seedUser(ctx);
  const smuggled = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    token: other.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { name: 'Valid Name', serverId: created.server.serverId },
  });
  assert.equal(smuggled.status, 400);
  assert.equal((await readJson(smuggled)).error.code, 'validation_error');

  // A different account can create its own server.
  const otherRes = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    token: other.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { name: 'Other Server' },
  });
  assert.equal(otherRes.status, 201);
  assert.notEqual((await readJson(otherRes)).server.serverId, created.server.serverId);
});

// ---------------------------------------------------------------------------
// Host enrollment
// ---------------------------------------------------------------------------

test('POST /v1/servers/register consumes enrollment token once and issues a server-bound host token', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);

  // Missing Idempotency-Key (contract: required).
  let res = await makeRequest(ctx.app, 'POST', '/v1/servers/register', {
    token: s.enrollmentToken,
    body: { livekitUrl: 'wss://voice.example.com' },
  });
  assert.equal(res.status, 400);
  assert.equal((await readJson(res)).error.code, 'bad_request');

  // Invalid token.
  res = await enrollHost(ctx, 'invalid-token-0123456789abcdef');
  assert.equal(res.status, 401);
  assert.equal((await readJson(res)).error.code, 'unauthorized');

  // Invalid payload does not consume the token.
  res = await enrollHost(ctx, s.enrollmentToken, { body: { livekitUrl: 'https://not-wss.example.com' } });
  assert.equal(res.status, 400);
  assert.equal((await readJson(res)).error.code, 'validation_error');

  // Cross-server injection via body is rejected as unknown field.
  res = await enrollHost(ctx, s.enrollmentToken, {
    body: { livekitUrl: 'wss://voice.example.com', serverId: uuidv7() },
  });
  assert.equal(res.status, 400);
  assert.equal((await readJson(res)).error.code, 'validation_error');

  // Valid enrollment.
  res = await enrollHost(ctx, s.enrollmentToken, {
    body: { livekitUrl: 'wss://voice.example.com', publicHost: 'voice.example.com' },
  });
  assert.equal(res.status, 200);
  const enrolled = await readJson(res);
  assert.deepEqual(Object.keys(enrolled).sort(), ['hostToken', 'hostTokenExpiresAt', 'iceServers', 'livekitUrl', 'serverId']);
  assert.equal(enrolled.serverId, s.serverId);
  assert.ok(enrolled.hostToken.length >= 16);
  assert.equal(enrolled.hostTokenExpiresAt, '2026-12-25T09:00:00.000Z');
  assert.equal(enrolled.livekitUrl, 'wss://voice.example.com');
  assert.deepEqual(enrolled.iceServers, []);

  const tokenRow = await ctx.db
    .prepare('SELECT * FROM host_tokens WHERE server_id = ?')
    .bind(s.serverId)
    .first();
  assert.equal(tokenRow.token_hash, await sha256Hex(enrolled.hostToken));
  assert.notEqual(tokenRow.token_hash, enrolled.hostToken);
  assert.equal(tokenRow.status, 'active');
  assert.equal(tokenRow.expires_at, '2026-12-25T09:00:00.000Z');

  const serverRow = await ctx.db.prepare('SELECT livekit_url FROM servers WHERE id = ?').bind(s.serverId).first();
  assert.equal(serverRow.livekit_url, 'wss://voice.example.com');

  // One-time replay -> conflict.
  res = await enrollHost(ctx, s.enrollmentToken);
  assert.equal(res.status, 409);
  assert.equal((await readJson(res)).error.code, 'conflict');

  // Expired enrollment token.
  const s2 = await createServerViaApi(ctx, { name: 'Expiring Server' });
  ctx.clock.advance(901);
  res = await enrollHost(ctx, s2.enrollmentToken);
  assert.equal(res.status, 401);
  assert.equal((await readJson(res)).error.code, 'expired');

  // Token not bound to any server -> unauthorized.
  await createServerViaApi(ctx, { name: 'Unbound Server' });
  const rawToken = 'unbound-token-0123456789abcdef';
  const nowMs = ctx.clock.now().getTime();
  await ctx.db
    .prepare(
      `INSERT INTO server_enrollment_tokens (token_hash, server_id, created_at, expires_at)
       VALUES (?, NULL, ?, ?)`,
    )
    .bind(await sha256Hex(rawToken), new Date(nowMs).toISOString(), new Date(nowMs + 600_000).toISOString())
    .run();
  res = await enrollHost(ctx, rawToken);
  assert.equal(res.status, 401);
  assert.equal((await readJson(res)).error.code, 'unauthorized');
});

test('enrollment token consumption is atomic under concurrent registration', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const [r1, r2] = await Promise.all([
    enrollHost(ctx, s.enrollmentToken),
    enrollHost(ctx, s.enrollmentToken),
  ]);
  const statuses = [r1.status, r2.status].sort((a, b) => a - b);
  assert.deepEqual(statuses, [200, 409]);
  const active = await ctx.db
    .prepare("SELECT COUNT(*) AS n FROM host_tokens WHERE server_id = ? AND status = 'active'")
    .bind(s.serverId)
    .first();
  assert.equal(active.n, 1);
});

// ---------------------------------------------------------------------------
// Heartbeat
// ---------------------------------------------------------------------------

test('heartbeat marks server online, tracks recovery after expiry and enforces host token scope', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const enrolled = await readJson(await enrollHost(ctx, s.enrollmentToken));

  // No Idempotency-Key required (not-required per contract).
  let res = await heartbeatRequest(ctx, s.serverId, enrolled.hostToken, {
    livekitHealthy: true,
    serverTime: T0,
    onlineUsers: 5,
  });
  assert.equal(res.status, 200);
  const hb1 = await readJson(res);
  assert.deepEqual(Object.keys(hb1).sort(), ['nextHeartbeatSeconds', 'serverId', 'serverTime', 'status']);
  assert.equal(hb1.serverId, s.serverId);
  assert.equal(hb1.status, 'online');
  assert.equal(hb1.nextHeartbeatSeconds, 30);
  assert.equal(hb1.serverTime, T0);

  let row = await ctx.db.prepare('SELECT * FROM server_heartbeats WHERE server_id = ?').bind(s.serverId).first();
  assert.equal(row.status, 'online');
  assert.equal(row.last_heartbeat_at, T0);
  assert.equal(row.expires_at, '2026-12-25T08:01:30.000Z');
  assert.equal(row.recovery_count, 1);
  assert.equal(row.last_recovered_at, T0);
  assert.equal(row.last_auth_key_hash, await sha256Hex(enrolled.hostToken));

  let serverRow = await ctx.db
    .prepare('SELECT online_user_count, updated_at FROM servers WHERE id = ?')
    .bind(s.serverId)
    .first();
  assert.equal(serverRow.online_user_count, 5);
  assert.equal(serverRow.updated_at, T0);

  let get = await readJson(await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}`));
  assert.equal(get.status, 'online');
  assert.equal(get.onlineUserCount, 5);
  assert.equal(get.lastHeartbeatAt, T0);

  // Within TTL: no recovery increment; omitted onlineUsers keeps the stored count.
  ctx.clock.advance(30);
  res = await heartbeatRequest(ctx, s.serverId, enrolled.hostToken);
  assert.equal(res.status, 200);
  row = await ctx.db.prepare('SELECT * FROM server_heartbeats WHERE server_id = ?').bind(s.serverId).first();
  assert.equal(row.recovery_count, 1);
  assert.equal(row.last_heartbeat_at, '2026-12-25T08:00:30.000Z');
  assert.equal(row.expires_at, '2026-12-25T08:02:00.000Z');
  serverRow = await ctx.db.prepare('SELECT online_user_count FROM servers WHERE id = ?').bind(s.serverId).first();
  assert.equal(serverRow.online_user_count, 5);

  // Wrong / missing / cross-server host token.
  const nowIsoText = ctx.clock.now().toISOString();
  const wrongToken = await makeRequest(ctx.app, 'POST', `/v1/servers/${s.serverId}/heartbeat`, {
    token: 'wrong-host-token-0123456789abcdef',
    body: { livekitHealthy: true, serverTime: nowIsoText },
  });
  assert.equal(wrongToken.status, 401);
  const missingToken = await makeRequest(ctx.app, 'POST', `/v1/servers/${s.serverId}/heartbeat`, {
    body: { livekitHealthy: true, serverTime: nowIsoText },
  });
  assert.equal(missingToken.status, 401);

  const other = await createServerViaApi(ctx, { name: 'Other Server' });
  const otherEnrolled = await readJson(await enrollHost(ctx, other.enrollmentToken));
  res = await heartbeatRequest(ctx, other.serverId, enrolled.hostToken);
  assert.equal(res.status, 401);
  res = await heartbeatRequest(ctx, s.serverId, otherEnrolled.hostToken);
  assert.equal(res.status, 401);

  // Invalid body.
  res = await heartbeatRequest(ctx, s.serverId, enrolled.hostToken, { livekitHealthy: true });
  assert.equal(res.status, 400);
  assert.equal((await readJson(res)).error.code, 'validation_error');
  res = await heartbeatRequest(ctx, s.serverId, enrolled.hostToken, {
    livekitHealthy: true,
    serverTime: nowIsoText,
    cpu: 50,
  });
  assert.equal(res.status, 400);

  // Advance past TTL -> offline, then recover with incremented counter.
  ctx.clock.advance(100);
  get = await readJson(await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}`));
  assert.equal(get.status, 'offline');
  res = await heartbeatRequest(ctx, s.serverId, enrolled.hostToken);
  assert.equal(res.status, 200);
  row = await ctx.db.prepare('SELECT * FROM server_heartbeats WHERE server_id = ?').bind(s.serverId).first();
  assert.equal(row.recovery_count, 2);
  assert.equal(row.last_recovered_at, ctx.clock.now().toISOString());
  get = await readJson(await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}`));
  assert.equal(get.status, 'online');
});

test('heartbeat slides the active host token expiry; offline hosts past TTL must be rotated by the owner', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const enrolled = await readJson(await enrollHost(ctx, s.enrollmentToken));

  // Advance to 10 minutes before the initial one-hour expiry, then heartbeat.
  ctx.clock.advance(50 * 60);
  let res = await heartbeatRequest(ctx, s.serverId, enrolled.hostToken);
  assert.equal(res.status, 200);

  let tokenRow = await ctx.db
    .prepare('SELECT status, expires_at FROM host_tokens WHERE server_id = ? AND status = ?')
    .bind(s.serverId, 'active')
    .first();
  assert.equal(tokenRow.status, 'active');
  // Sliding renewal: now + 1 hour, without issuing or storing a new raw token.
  assert.equal(tokenRow.expires_at, '2026-12-25T09:50:00.000Z');
  const activeCount = await ctx.db
    .prepare("SELECT COUNT(*) AS n FROM host_tokens WHERE server_id = ? AND status = 'active'")
    .bind(s.serverId)
    .first();
  assert.equal(activeCount.n, 1);

  // Still valid after the original expiry because heartbeats kept it alive.
  ctx.clock.advance(15 * 60);
  res = await heartbeatRequest(ctx, s.serverId, enrolled.hostToken);
  assert.equal(res.status, 200);
  tokenRow = await ctx.db
    .prepare('SELECT expires_at FROM host_tokens WHERE server_id = ? AND status = ?')
    .bind(s.serverId, 'active')
    .first();
  assert.equal(tokenRow.expires_at, '2026-12-25T10:05:00.000Z');

  // A host that stays offline longer than the token TTL genuinely expires.
  const offline = await createServerViaApi(ctx, { name: 'Offline Server' });
  const offlineEnrolled = await readJson(await enrollHost(ctx, offline.enrollmentToken));
  ctx.clock.advance(3700);
  res = await heartbeatRequest(ctx, offline.serverId, offlineEnrolled.hostToken);
  assert.equal(res.status, 401);
  assert.equal((await readJson(res)).error.code, 'expired');
});

// ---------------------------------------------------------------------------
// PATCH / DELETE server
// ---------------------------------------------------------------------------

test('PATCH /v1/servers/{serverId} is owner-only and validates limits, STUN-only ICE and wss livekitUrl', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const admin = await addMember(ctx, s.serverId, { role: 'admin' });
  const member = await addMember(ctx, s.serverId, { role: 'member' });
  const outsider = await seedUser(ctx);
  const url = `/v1/servers/${s.serverId}`;

  // Permission matrix.
  assert.equal((await makeRequest(ctx.app, 'PATCH', url, { token: admin.token, body: { name: 'Admin Edit' } })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'PATCH', url, { token: member.token, body: { name: 'Member Edit' } })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'PATCH', url, { token: outsider.token, body: { name: 'Outsider Edit' } })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'PATCH', url, { body: { name: 'Anon Edit' } })).status, 401);
  const unknown = await makeRequest(ctx.app, 'PATCH', `/v1/servers/${uuidv7()}`, {
    token: s.ownerToken,
    body: { name: 'Nope Server' },
  });
  assert.equal(unknown.status, 404);

  // Owner updates metadata + limits; null upload/download limits round-trip via DB 0.
  let res = await makeRequest(ctx.app, 'PATCH', url, {
    token: s.ownerToken,
    body: {
      name: 'Renamed Server',
      description: 'Updated description',
      region: null,
      discoveryVisible: true,
      limits: {
        maxConcurrentUsers: 200,
        maxChannels: 30,
        maxLivestreams: 5,
        maxUploadBytesPerUser: null,
        maxDownloadBytesPerUser: 1000,
      },
    },
  });
  assert.equal(res.status, 200);
  let body = await readJson(res);
  assertServerShape(body);
  assert.equal(body.name, 'Renamed Server');
  assert.equal(body.description, 'Updated description');
  assert.equal(body.region, null);
  assert.equal(body.limits.maxConcurrentUsers, 200);
  assert.equal(body.limits.maxChannels, 30);
  assert.equal(body.limits.maxLivestreams, 5);
  assert.equal(body.limits.maxUploadBytesPerUser, null);
  assert.equal(body.limits.maxDownloadBytesPerUser, 1000);

  let row = await ctx.db.prepare('SELECT * FROM servers WHERE id = ?').bind(s.serverId).first();
  assert.equal(row.name, 'Renamed Server');
  assert.equal(row.max_upload_bytes_per_user, 0);
  assert.equal(row.max_download_bytes_per_user, 1000);

  // TURN rejected; STUN accepted and persisted.
  res = await makeRequest(ctx.app, 'PATCH', url, {
    token: s.ownerToken,
    body: { iceServers: [{ urls: ['turn:turn.example.com:3478'] }] },
  });
  assert.equal(res.status, 400);
  assert.equal((await readJson(res)).error.code, 'validation_error');

  res = await makeRequest(ctx.app, 'PATCH', url, {
    token: s.ownerToken,
    body: { iceServers: [{ urls: ['stun:stun.example.com:3478', 'turn:turn.example.com:3478'] }] },
  });
  assert.equal(res.status, 400);

  res = await makeRequest(ctx.app, 'PATCH', url, {
    token: s.ownerToken,
    body: { iceServers: [{ urls: ['stun:stun.example.com:3478'], username: 'u', credential: 'c' }] },
  });
  assert.equal(res.status, 200);
  body = await readJson(res);
  assert.deepEqual(body.iceServers, [{ urls: ['stun:stun.example.com:3478'], username: 'u', credential: 'c' }]);
  row = await ctx.db.prepare('SELECT ice_servers_json FROM servers WHERE id = ?').bind(s.serverId).first();
  assert.ok(!row.ice_servers_json.includes('turn:'));

  // livekitUrl must be wss://
  for (const badUrl of ['https://voice.example.com', 'ws://voice.example.com', 'wss://bad host', 'http://x']) {
    res = await makeRequest(ctx.app, 'PATCH', url, { token: s.ownerToken, body: { livekitUrl: badUrl } });
    assert.equal(res.status, 400, `expected rejection for ${badUrl}`);
    assert.equal((await readJson(res)).error.code, 'validation_error');
  }
  res = await makeRequest(ctx.app, 'PATCH', url, {
    token: s.ownerToken,
    body: { livekitUrl: 'wss://new.example.com' },
  });
  assert.equal(res.status, 200);
  assert.equal((await readJson(res)).livekitUrl, 'wss://new.example.com');

  // Validation errors.
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', url, { token: s.ownerToken, body: { unknownField: 1 } })).status,
    400,
  );
  assert.equal(
    (
      await makeRequest(ctx.app, 'PATCH', url, {
        token: s.ownerToken,
        body: { limits: { maxUploadBytesPerUser: 5000000001 } },
      })
    ).status,
    400,
  );
  assert.equal(
    (
      await makeRequest(ctx.app, 'PATCH', url, {
        token: s.ownerToken,
        body: { limits: { maxLivestreams: -1 } },
      })
    ).status,
    400,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', url, { token: s.ownerToken, body: { limits: { extra: 1 } } })).status,
    400,
  );

  const auditRow = await ctx.db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE action = 'server.update' AND server_id = ?")
    .bind(s.serverId)
    .first();
  assert.ok(auditRow.n >= 1);
});

test('DELETE /v1/servers/{serverId} is owner-only, soft deletes, revokes host tokens and writes audit', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const enrolled = await readJson(await enrollHost(ctx, s.enrollmentToken));
  const admin = await addMember(ctx, s.serverId, { role: 'admin' });
  const member = await addMember(ctx, s.serverId, { role: 'member' });
  const outsider = await seedUser(ctx);
  const url = `/v1/servers/${s.serverId}`;

  assert.equal((await makeRequest(ctx.app, 'DELETE', url, { token: admin.token })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'DELETE', url, { token: member.token })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'DELETE', url, { token: outsider.token })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'DELETE', url)).status, 401);

  const res = await makeRequest(ctx.app, 'DELETE', url, { token: s.ownerToken });
  assert.equal(res.status, 204);
  assert.equal(await res.text(), '');

  const row = await ctx.db.prepare('SELECT status, deleted_at FROM servers WHERE id = ?').bind(s.serverId).first();
  assert.equal(row.status, 'deleted');
  assert.equal(row.deleted_at, T0);
  const tokenRow = await ctx.db.prepare('SELECT status FROM host_tokens WHERE server_id = ?').bind(s.serverId).first();
  assert.equal(tokenRow.status, 'revoked');

  assert.equal((await makeRequest(ctx.app, 'GET', url)).status, 404);
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', url, { token: s.ownerToken, body: { name: 'Ghost Server' } })).status,
    404,
  );
  assert.equal((await makeRequest(ctx.app, 'DELETE', url, { token: s.ownerToken })).status, 404);
  assert.equal((await heartbeatRequest(ctx, s.serverId, enrolled.hostToken)).status, 401);

  const auditRow = await ctx.db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE action = 'server.delete' AND server_id = ?")
    .bind(s.serverId)
    .first();
  assert.equal(auditRow.n, 1);
});

// ---------------------------------------------------------------------------
// Host token rotation
// ---------------------------------------------------------------------------

test('POST rotate-host-token revokes the old token, issues a new one and is idempotent', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const enrolled = await readJson(await enrollHost(ctx, s.enrollmentToken));
  const admin = await addMember(ctx, s.serverId, { role: 'admin' });
  const url = `/v1/servers/${s.serverId}/rotate-host-token`;
  assert.equal((await heartbeatRequest(ctx, s.serverId, enrolled.hostToken)).status, 200);

  // Missing Idempotency-Key / non-owner / unauthenticated.
  assert.equal((await makeRequest(ctx.app, 'POST', url, { token: s.ownerToken })).status, 400);
  assert.equal(
    (await makeRequest(ctx.app, 'POST', url, { token: admin.token, headers: { 'Idempotency-Key': uuidv7() } })).status,
    403,
  );
  assert.equal((await makeRequest(ctx.app, 'POST', url, { headers: { 'Idempotency-Key': uuidv7() } })).status, 401);

  const key = uuidv7();
  const first = await makeRequest(ctx.app, 'POST', url, {
    token: s.ownerToken,
    headers: { 'Idempotency-Key': key },
  });
  assert.equal(first.status, 200);
  const rotated = await readJson(first);
  assert.deepEqual(Object.keys(rotated).sort(), ['hostToken', 'hostTokenExpiresAt', 'serverId']);
  assert.equal(rotated.serverId, s.serverId);
  assert.notEqual(rotated.hostToken, enrolled.hostToken);
  assert.equal(rotated.hostTokenExpiresAt, '2026-12-25T09:00:00.000Z');

  // Old token rejected, new token accepted.
  assert.equal((await heartbeatRequest(ctx, s.serverId, enrolled.hostToken)).status, 401);
  assert.equal((await heartbeatRequest(ctx, s.serverId, rotated.hostToken)).status, 200);

  // Replay returns the same token and does not revoke it.
  const replay = await makeRequest(ctx.app, 'POST', url, {
    token: s.ownerToken,
    headers: { 'Idempotency-Key': key },
  });
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), rotated);
  assert.equal((await heartbeatRequest(ctx, s.serverId, rotated.hostToken)).status, 200);

  // Same key + different payload -> idempotency_conflict.
  const conflict = await makeRequest(ctx.app, 'POST', url, {
    token: s.ownerToken,
    headers: { 'Idempotency-Key': key },
    body: { force: true },
  });
  assert.equal(conflict.status, 409);
  assert.equal((await readJson(conflict)).error.code, 'idempotency_conflict');

  const active = await ctx.db
    .prepare("SELECT COUNT(*) AS n FROM host_tokens WHERE server_id = ? AND status = 'active'")
    .bind(s.serverId)
    .first();
  assert.equal(active.n, 1);
  const oldRow = await ctx.db
    .prepare('SELECT status, rotated_at FROM host_tokens WHERE token_hash = ?')
    .bind(await sha256Hex(enrolled.hostToken))
    .first();
  assert.equal(oldRow.status, 'revoked');
  assert.equal(oldRow.rotated_at, T0);
  const auditRow = await ctx.db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE action = 'host_token.rotate' AND server_id = ?")
    .bind(s.serverId)
    .first();
  assert.equal(auditRow.n, 1);
});

// ---------------------------------------------------------------------------
// Members
// ---------------------------------------------------------------------------

test('GET members paginates for server members and binds cursors to the caller', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const admin = await addMember(ctx, s.serverId, { role: 'admin', nickname: 'Mod' });
  const member = await addMember(ctx, s.serverId, { role: 'member' });
  await addMember(ctx, s.serverId, { role: 'member' });
  const outsider = await seedUser(ctx);
  const url = `/v1/servers/${s.serverId}/members`;

  assert.equal((await makeRequest(ctx.app, 'GET', url)).status, 401);
  assert.equal((await makeRequest(ctx.app, 'GET', url, { token: outsider.token })).status, 403);

  let res = await makeRequest(ctx.app, 'GET', url, { token: member.token });
  assert.equal(res.status, 200);
  const all = await readJson(res);
  assert.equal(all.items.length, 4);
  assert.equal(all.hasMore, false);
  assert.equal(all.nextCursor, null);
  for (const item of all.items) {
    assert.deepEqual(Object.keys(item).sort(), MEMBER_KEYS);
    assert.equal(item.serverId, s.serverId);
  }
  const ownerItem = all.items.find((i) => i.userId === s.ownerId);
  assert.equal(ownerItem.role, 'owner');
  assert.equal(ownerItem.nickname, null);
  assert.equal(ownerItem.mutedUntil, null);
  assert.equal(ownerItem.bannedUntil, null);
  assert.equal(all.items.find((i) => i.userId === admin.accountId).nickname, 'Mod');

  // Pagination with limit=2.
  const page1 = await readJson(await makeRequest(ctx.app, 'GET', `${url}?limit=2`, { token: s.ownerToken }));
  assert.equal(page1.items.length, 2);
  assert.equal(page1.hasMore, true);
  const page2Res = await makeRequest(
    ctx.app,
    'GET',
    `${url}?limit=2&cursor=${encodeURIComponent(page1.nextCursor)}`,
    { token: s.ownerToken },
  );
  assert.equal(page2Res.status, 200);
  const page2 = await readJson(page2Res);
  assert.equal(page2.items.length, 2);
  assert.equal(page2.hasMore, false);
  assert.equal(page2.nextCursor, null);
  assert.equal(new Set([...page1.items, ...page2.items].map((i) => i.userId)).size, 4);

  // Cursor bound to principal: member's cursor cannot be used by owner.
  const memberPage1 = await readJson(await makeRequest(ctx.app, 'GET', `${url}?limit=2`, { token: member.token }));
  const crossPrincipal = await makeRequest(
    ctx.app,
    'GET',
    `${url}?limit=2&cursor=${encodeURIComponent(memberPage1.nextCursor)}`,
    { token: s.ownerToken },
  );
  assert.equal(crossPrincipal.status, 400);
  assert.equal((await readJson(crossPrincipal)).error.code, 'bad_request');
});

test('PATCH member role enforces hierarchy, rejects owner grants/guest and is server-scoped', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const admin = await addMember(ctx, s.serverId, { role: 'admin' });
  const admin2 = await addMember(ctx, s.serverId, { role: 'admin' });
  const member = await addMember(ctx, s.serverId, { role: 'member' });
  const member2 = await addMember(ctx, s.serverId, { role: 'member' });
  const member3 = await addMember(ctx, s.serverId, { role: 'member' });
  const other = await createServerViaApi(ctx, { name: 'Other Server' });
  const otherMember = await addMember(ctx, other.serverId, { role: 'member' });
  const base = `/v1/servers/${s.serverId}/members`;

  // Owner promotes member -> admin.
  let res = await makeRequest(ctx.app, 'PATCH', `${base}/${member.accountId}`, {
    token: s.ownerToken,
    body: { role: 'admin' },
  });
  assert.equal(res.status, 200);
  const updated = await readJson(res);
  assert.deepEqual(Object.keys(updated).sort(), MEMBER_KEYS);
  assert.equal(updated.role, 'admin');
  assert.equal(updated.userId, member.accountId);
  const row = await ctx.db
    .prepare('SELECT role FROM server_memberships WHERE server_id = ? AND account_id = ?')
    .bind(s.serverId, member.accountId)
    .first();
  assert.equal(row.role, 'admin');

  // Cannot grant owner; cannot change owner; admin cannot act on owner or peer admin.
  res = await makeRequest(ctx.app, 'PATCH', `${base}/${member2.accountId}`, {
    token: s.ownerToken,
    body: { role: 'owner' },
  });
  assert.equal(res.status, 403);
  assert.equal((await readJson(res)).error.code, 'forbidden');

  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', `${base}/${s.ownerId}`, { token: s.ownerToken, body: { role: 'member' } })).status,
    403,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', `${base}/${s.ownerId}`, { token: admin.token, body: { role: 'member' } })).status,
    403,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', `${base}/${admin2.accountId}`, { token: admin.token, body: { role: 'member' } })).status,
    403,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', `${base}/${member.accountId}`, { token: admin.token, body: { role: 'member' } })).status,
    403,
  );

  // Admin can promote a regular member.
  res = await makeRequest(ctx.app, 'PATCH', `${base}/${member2.accountId}`, {
    token: admin.token,
    body: { role: 'admin' },
  });
  assert.equal(res.status, 200);
  assert.equal((await readJson(res)).role, 'admin');

  // Regular member cannot change roles.
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', `${base}/${member3.accountId}`, { token: member3.token, body: { role: 'admin' } })).status,
    403,
  );

  // guest / unknown role / unknown field rejected.
  res = await makeRequest(ctx.app, 'PATCH', `${base}/${member3.accountId}`, {
    token: s.ownerToken,
    body: { role: 'guest' },
  });
  assert.equal(res.status, 400);
  assert.equal((await readJson(res)).error.code, 'validation_error');
  res = await makeRequest(ctx.app, 'PATCH', `${base}/${member3.accountId}`, {
    token: s.ownerToken,
    body: { role: 'superadmin' },
  });
  assert.equal(res.status, 400);
  res = await makeRequest(ctx.app, 'PATCH', `${base}/${member3.accountId}`, {
    token: s.ownerToken,
    body: { role: 'member', serverId: other.serverId },
  });
  assert.equal(res.status, 400);

  // Cross-server isolation.
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', `${base}/${otherMember.accountId}`, { token: s.ownerToken, body: { role: 'admin' } })).status,
    404,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', `/v1/servers/${other.serverId}/members/${otherMember.accountId}`, {
      token: s.ownerToken,
      body: { role: 'admin' },
    })).status,
    403,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'PATCH', `${base}/${uuidv7()}`, { token: s.ownerToken, body: { role: 'member' } })).status,
    404,
  );

  const auditRow = await ctx.db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE action = 'server.member_role_update' AND server_id = ?")
    .bind(s.serverId)
    .first();
  assert.ok(auditRow.n >= 2);
});

test('DELETE member kicks within the server only and refuses owner / peer admin', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const admin = await addMember(ctx, s.serverId, { role: 'admin' });
  const admin2 = await addMember(ctx, s.serverId, { role: 'admin' });
  const member = await addMember(ctx, s.serverId, { role: 'member' });
  const other = await createServerViaApi(ctx, { name: 'Other Server' });
  const otherMember = await addMember(ctx, other.serverId, { role: 'member' });
  const base = `/v1/servers/${s.serverId}/members`;

  assert.equal((await makeRequest(ctx.app, 'DELETE', `${base}/${s.ownerId}`, { token: admin.token })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'DELETE', `${base}/${admin2.accountId}`, { token: admin.token })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'DELETE', `${base}/${admin.accountId}`, { token: member.token })).status, 403);
  assert.equal((await makeRequest(ctx.app, 'DELETE', `${base}/${otherMember.accountId}`, { token: s.ownerToken })).status, 404);
  assert.equal(
    (await makeRequest(ctx.app, 'DELETE', `/v1/servers/${other.serverId}/members/${otherMember.accountId}`, { token: s.ownerToken })).status,
    403,
  );

  // Owner kicks member -> status left, access revoked, hidden from list.
  let res = await makeRequest(ctx.app, 'DELETE', `${base}/${member.accountId}`, { token: s.ownerToken });
  assert.equal(res.status, 204);
  let row = await ctx.db
    .prepare('SELECT status FROM server_memberships WHERE server_id = ? AND account_id = ?')
    .bind(s.serverId, member.accountId)
    .first();
  assert.equal(row.status, 'left');
  assert.equal((await makeRequest(ctx.app, 'GET', base, { token: member.token })).status, 403);
  const list = await readJson(await makeRequest(ctx.app, 'GET', base, { token: s.ownerToken }));
  assert.ok(!list.items.some((i) => i.userId === member.accountId));
  assert.equal((await makeRequest(ctx.app, 'DELETE', `${base}/${member.accountId}`, { token: s.ownerToken })).status, 404);

  // Owner kicks an admin.
  res = await makeRequest(ctx.app, 'DELETE', `${base}/${admin2.accountId}`, { token: s.ownerToken });
  assert.equal(res.status, 204);

  const auditRow = await ctx.db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE action = 'server.member_kick' AND server_id = ?")
    .bind(s.serverId)
    .first();
  assert.equal(auditRow.n, 2);
});

// ---------------------------------------------------------------------------
// Bans / mutes
// ---------------------------------------------------------------------------

test('POST/DELETE bans persist moderation, enforce hierarchy/idempotency and never target the owner', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const admin = await addMember(ctx, s.serverId, { role: 'admin' });
  const admin2 = await addMember(ctx, s.serverId, { role: 'admin' });
  const member = await addMember(ctx, s.serverId, { role: 'member' });
  const member2 = await addMember(ctx, s.serverId, { role: 'member' });
  const other = await createServerViaApi(ctx, { name: 'Other Server' });
  const otherMember = await addMember(ctx, other.serverId, { role: 'member' });
  const url = `/v1/servers/${s.serverId}/bans`;

  const key = uuidv7();
  const payload = { userId: member.accountId, reason: 'spam', expiresAt: '2026-12-25T09:00:00Z' };

  // Missing Idempotency-Key.
  let res = await makeRequest(ctx.app, 'POST', url, { token: admin.token, body: payload });
  assert.equal(res.status, 400);
  assert.equal((await readJson(res)).error.code, 'bad_request');

  res = await makeRequest(ctx.app, 'POST', url, {
    token: admin.token,
    headers: { 'Idempotency-Key': key },
    body: payload,
  });
  assert.equal(res.status, 201);
  const ban = await readJson(res);
  assert.deepEqual(Object.keys(ban).sort(), MODERATION_KEYS);
  assert.equal(ban.action, 'ban');
  assert.equal(ban.serverId, s.serverId);
  assert.equal(ban.userId, member.accountId);
  assert.equal(ban.reason, 'spam');
  assert.equal(ban.expiresAt, '2026-12-25T09:00:00.000Z');
  assert.equal(ban.createdBy, admin.accountId);
  assert.equal(ban.createdAt, T0);
  assert.ok(isUuid7(ban.recordId));

  let row = await ctx.db
    .prepare('SELECT status, banned_until_at FROM server_memberships WHERE server_id = ? AND account_id = ?')
    .bind(s.serverId, member.accountId)
    .first();
  assert.equal(row.status, 'banned');
  assert.equal(row.banned_until_at, '2026-12-25T09:00:00.000Z');

  // Idempotent replay returns the identical record; different payload conflicts.
  const replay = await makeRequest(ctx.app, 'POST', url, {
    token: admin.token,
    headers: { 'Idempotency-Key': key },
    body: payload,
  });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), ban);

  res = await makeRequest(ctx.app, 'POST', url, {
    token: admin.token,
    headers: { 'Idempotency-Key': key },
    body: { ...payload, reason: 'different' },
  });
  assert.equal(res.status, 409);
  assert.equal((await readJson(res)).error.code, 'idempotency_conflict');

  // Banned member loses server access.
  assert.equal(
    (await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}/members`, { token: member.token })).status,
    403,
  );

  // Hierarchy: never ban owner; admin cannot ban peer admin; owner can ban admin.
  const banOwner = await makeRequest(ctx.app, 'POST', url, {
    token: admin.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: s.ownerId },
  });
  assert.equal(banOwner.status, 403);
  const ownerBanSelf = await makeRequest(ctx.app, 'POST', url, {
    token: s.ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: s.ownerId },
  });
  assert.equal(ownerBanSelf.status, 403);
  const adminOnAdmin = await makeRequest(ctx.app, 'POST', url, {
    token: admin.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: admin2.accountId },
  });
  assert.equal(adminOnAdmin.status, 403);
  const ownerOnAdmin = await makeRequest(ctx.app, 'POST', url, {
    token: s.ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: admin2.accountId },
  });
  assert.equal(ownerOnAdmin.status, 201);

  // Cross-server targets / callers rejected.
  res = await makeRequest(ctx.app, 'POST', url, {
    token: s.ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: otherMember.accountId },
  });
  assert.equal(res.status, 404);
  res = await makeRequest(ctx.app, 'POST', `/v1/servers/${other.serverId}/bans`, {
    token: s.ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: member2.accountId },
  });
  assert.equal(res.status, 403);
  res = await makeRequest(ctx.app, 'POST', `/v1/servers/${other.serverId}/bans`, {
    token: admin.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: otherMember.accountId },
  });
  assert.equal(res.status, 403);

  // Invalid payloads.
  for (const bad of [
    {},
    { userId: 'nope' },
    { userId: member2.accountId, reason: 'x'.repeat(281) },
    { userId: member2.accountId, expiresAt: '2026-12-25T07:00:00Z' },
    { userId: member2.accountId, serverId: other.serverId },
  ]) {
    res = await makeRequest(ctx.app, 'POST', url, {
      token: s.ownerToken,
      headers: { 'Idempotency-Key': uuidv7() },
      body: bad,
    });
    assert.equal(res.status, 400, `expected 400 for ${JSON.stringify(bad)}`);
    assert.equal((await readJson(res)).error.code, 'validation_error');
  }

  // Unban restores access; second unban -> 404.
  res = await makeRequest(ctx.app, 'DELETE', `${url}/${member.accountId}`, { token: s.ownerToken });
  assert.equal(res.status, 204);
  row = await ctx.db
    .prepare('SELECT status, banned_until_at FROM server_memberships WHERE server_id = ? AND account_id = ?')
    .bind(s.serverId, member.accountId)
    .first();
  assert.equal(row.status, 'active');
  assert.equal(row.banned_until_at, null);
  assert.equal(
    (await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}/members`, { token: member.token })).status,
    200,
  );
  assert.equal((await makeRequest(ctx.app, 'DELETE', `${url}/${member.accountId}`, { token: s.ownerToken })).status, 404);

  // Cross-server unban / admin-on-owner.
  assert.equal(
    (await makeRequest(ctx.app, 'DELETE', `${url}/${otherMember.accountId}`, { token: s.ownerToken })).status,
    404,
  );
  assert.equal((await makeRequest(ctx.app, 'DELETE', `${url}/${s.ownerId}`, { token: admin.token })).status, 403);
  assert.equal(
    (await makeRequest(ctx.app, 'DELETE', `/v1/servers/${other.serverId}/bans/${otherMember.accountId}`, { token: s.ownerToken })).status,
    403,
  );

  const audits = await ctx.db
    .prepare("SELECT action, COUNT(*) AS n FROM audit_logs WHERE server_id = ? AND action IN ('server.ban','server.unban') GROUP BY action")
    .bind(s.serverId)
    .all();
  const counts = Object.fromEntries(audits.results.map((r) => [r.action, r.n]));
  assert.ok(counts['server.ban'] >= 2);
  assert.equal(counts['server.unban'], 1);
});

test('POST/DELETE mutes persist muted_until_at with idempotency and hierarchy rules', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const admin = await addMember(ctx, s.serverId, { role: 'admin' });
  const admin2 = await addMember(ctx, s.serverId, { role: 'admin' });
  const member = await addMember(ctx, s.serverId, { role: 'member' });
  const member2 = await addMember(ctx, s.serverId, { role: 'member' });
  const other = await createServerViaApi(ctx, { name: 'Other Server' });
  const otherMember = await addMember(ctx, other.serverId, { role: 'member' });
  const url = `/v1/servers/${s.serverId}/mutes`;

  const key = uuidv7();
  const payload = { userId: member.accountId, reason: 'loud', expiresAt: '2026-12-25T09:00:00Z' };
  let res = await makeRequest(ctx.app, 'POST', url, {
    token: admin.token,
    headers: { 'Idempotency-Key': key },
    body: payload,
  });
  assert.equal(res.status, 201);
  const mute = await readJson(res);
  assert.deepEqual(Object.keys(mute).sort(), MODERATION_KEYS);
  assert.equal(mute.action, 'mute');
  assert.equal(mute.expiresAt, '2026-12-25T09:00:00.000Z');
  assert.equal(mute.createdBy, admin.accountId);

  let row = await ctx.db
    .prepare('SELECT muted_until_at FROM server_memberships WHERE server_id = ? AND account_id = ?')
    .bind(s.serverId, member.accountId)
    .first();
  assert.equal(row.muted_until_at, '2026-12-25T09:00:00.000Z');

  const list = await readJson(await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}/members`, { token: s.ownerToken }));
  assert.equal(list.items.find((i) => i.userId === member.accountId).mutedUntil, '2026-12-25T09:00:00.000Z');

  // Idempotent replay / conflict.
  const replay = await makeRequest(ctx.app, 'POST', url, {
    token: admin.token,
    headers: { 'Idempotency-Key': key },
    body: payload,
  });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), mute);

  res = await makeRequest(ctx.app, 'POST', url, {
    token: admin.token,
    headers: { 'Idempotency-Key': key },
    body: { ...payload, reason: 'changed' },
  });
  assert.equal(res.status, 409);
  assert.equal((await readJson(res)).error.code, 'idempotency_conflict');

  // Indefinite mute (no expiresAt) -> far-future RFC3339 sentinel.
  res = await makeRequest(ctx.app, 'POST', url, {
    token: s.ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: member2.accountId },
  });
  assert.equal(res.status, 201);
  const indefinite = await readJson(res);
  assert.match(indefinite.expiresAt, /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$/);
  assert.equal(indefinite.reason, null);
  row = await ctx.db
    .prepare('SELECT muted_until_at FROM server_memberships WHERE server_id = ? AND account_id = ?')
    .bind(s.serverId, member2.accountId)
    .first();
  assert.equal(row.muted_until_at, indefinite.expiresAt);

  // Hierarchy.
  assert.equal(
    (await makeRequest(ctx.app, 'POST', url, { token: admin.token, headers: { 'Idempotency-Key': uuidv7() }, body: { userId: s.ownerId } })).status,
    403,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'POST', url, { token: admin.token, headers: { 'Idempotency-Key': uuidv7() }, body: { userId: admin2.accountId } })).status,
    403,
  );

  // Cross-server.
  assert.equal(
    (await makeRequest(ctx.app, 'POST', url, { token: s.ownerToken, headers: { 'Idempotency-Key': uuidv7() }, body: { userId: otherMember.accountId } })).status,
    404,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'POST', `/v1/servers/${other.serverId}/mutes`, {
      token: s.ownerToken,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { userId: otherMember.accountId },
    })).status,
    403,
  );

  // Revoke.
  res = await makeRequest(ctx.app, 'DELETE', `${url}/${member.accountId}`, { token: s.ownerToken });
  assert.equal(res.status, 204);
  row = await ctx.db
    .prepare('SELECT muted_until_at FROM server_memberships WHERE server_id = ? AND account_id = ?')
    .bind(s.serverId, member.accountId)
    .first();
  assert.equal(row.muted_until_at, null);
  assert.equal((await makeRequest(ctx.app, 'DELETE', `${url}/${member.accountId}`, { token: s.ownerToken })).status, 404);
  assert.equal((await makeRequest(ctx.app, 'DELETE', `${url}/${s.ownerId}`, { token: admin.token })).status, 403);
  assert.equal(
    (await makeRequest(ctx.app, 'DELETE', `${url}/${otherMember.accountId}`, { token: s.ownerToken })).status,
    404,
  );
  assert.equal(
    (await makeRequest(ctx.app, 'DELETE', `/v1/servers/${other.serverId}/mutes/${otherMember.accountId}`, { token: s.ownerToken })).status,
    403,
  );

  const audits = await ctx.db
    .prepare("SELECT action, COUNT(*) AS n FROM audit_logs WHERE server_id = ? AND action IN ('server.mute','server.unmute') GROUP BY action")
    .bind(s.serverId)
    .all();
  const counts = Object.fromEntries(audits.results.map((r) => [r.action, r.n]));
  assert.equal(counts['server.mute'], 2);
  assert.equal(counts['server.unmute'], 1);
});

// ---------------------------------------------------------------------------
// My servers + member-visible server metadata
// ---------------------------------------------------------------------------

test('GET /v1/servers/mine rejects anonymous callers and lists caller servers ignoring visibility/heartbeat', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const other = await createServerViaApi(ctx, { name: 'Other Server' });
  const member = await addMember(ctx, other.serverId, { role: 'member' });

  // Anonymous -> 401.
  const anon = await makeRequest(ctx.app, 'GET', '/v1/servers/mine');
  assert.equal(anon.status, 401);
  assert.equal((await readJson(anon)).error.code, 'unauthorized');

  // Owner sees only their own server, role owner.
  const mine = await readJson(await makeRequest(ctx.app, 'GET', '/v1/servers/mine', { token: s.ownerToken }));
  assert.equal(mine.hasMore, false);
  assert.equal(mine.nextCursor, null);
  assert.equal(mine.items.length, 1);
  assert.equal(mine.items[0].server.serverId, s.serverId);
  assert.equal(mine.items[0].role, 'owner');
  assertServerShape(mine.items[0].server);

  // Member sees only the other server, role member.
  const mineMember = await readJson(await makeRequest(ctx.app, 'GET', '/v1/servers/mine', { token: member.token }));
  assert.equal(mineMember.items.length, 1);
  assert.equal(mineMember.items[0].server.serverId, other.serverId);
  assert.equal(mineMember.items[0].role, 'member');

  // Hide the owner's server; mine still returns it even though it is offline.
  await makeRequest(ctx.app, 'PATCH', `/v1/servers/${s.serverId}`, {
    token: s.ownerToken,
    body: { discoveryVisible: false },
  });
  const mineHidden = await readJson(await makeRequest(ctx.app, 'GET', '/v1/servers/mine', { token: s.ownerToken }));
  assert.equal(mineHidden.items.length, 1);
  assert.equal(mineHidden.items[0].server.discoveryVisible, false);
  assert.equal(mineHidden.items[0].server.status, 'offline');
});

test('GET /v1/servers/{serverId} reveals hidden/offline servers to active members only', async () => {
  const ctx = setup();
  const s = await createServerViaApi(ctx);
  const member = await addMember(ctx, s.serverId, { role: 'member' });
  const outsider = await seedAccount(ctx.db);
  const outsiderSession = await seedSession(ctx.db, outsider);

  await makeRequest(ctx.app, 'PATCH', `/v1/servers/${s.serverId}`, {
    token: s.ownerToken,
    body: { discoveryVisible: false },
  });

  // No token / non-member -> 404 (no existence leak).
  assert.equal((await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}`)).status, 404);
  assert.equal(
    (await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}`, { token: outsiderSession.token })).status,
    404,
  );

  // Active member -> full server payload.
  const memberRes = await makeRequest(ctx.app, 'GET', `/v1/servers/${s.serverId}`, { token: member.token });
  assert.equal(memberRes.status, 200);
  const memberBody = await readJson(memberRes);
  assert.equal(memberBody.serverId, s.serverId);
  assert.equal(memberBody.discoveryVisible, false);
  assertServerShape(memberBody);

  // A public server remains readable anonymously.
  const other = await createServerViaApi(ctx, { name: 'Other Server' });
  const pub = await makeRequest(ctx.app, 'GET', `/v1/servers/${other.serverId}`);
  assert.equal(pub.status, 200);
  assert.equal((await readJson(pub)).serverId, other.serverId);

  // Unknown server id -> 404.
  assert.equal(
    (await makeRequest(ctx.app, 'GET', `/v1/servers/${uuidv7()}`, { token: s.ownerToken })).status,
    404,
  );
});

// ---------------------------------------------------------------------------
// Rate limiting
// ---------------------------------------------------------------------------

test('public discovery enforces rate limiting with 429 and Retry-After', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const denying = {
    check() {
      return {
        allowed: false,
        limit: 2,
        remaining: 0,
        resetAtMs: clock.now().getTime() + 60_000,
        resetUnixSeconds: Math.floor(clock.now().getTime() / 1000) + 60,
        retryAfterSeconds: 42,
      };
    },
  };
  const app = createApp({ db, now: clock.now, registerRoutes: registerServerRoutes, rateLimiter: denying });
  const res = await makeRequest(app, 'GET', '/v1/servers');
  assert.equal(res.status, 429);
  const body = await readJson(res);
  assert.equal(body.error.code, 'rate_limited');
  assert.equal(res.headers.get('Retry-After'), '42');
  assert.equal(res.headers.get('X-RateLimit-Limit'), '2');
  assert.equal(res.headers.get('X-RateLimit-Remaining'), '0');
});
