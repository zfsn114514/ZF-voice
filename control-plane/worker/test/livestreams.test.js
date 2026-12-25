// Tests for the cross-server livestream domain routes
// (src/routes/livestreams.js) against the real D1 schema via the memory harness.

import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';

import { createApp } from '../src/app.js';
import { issueHostToken } from '../src/auth/sessions.js';
import { uuidv7 } from '../src/auth/tokens.js';
import { registerLivestreamRoutes } from '../src/routes/livestreams.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';
const LIVEKIT_ENV = {
  LIVEKIT_API_KEY: 'lk_test_key',
  LIVEKIT_API_SECRET: 'test-secret-that-is-long-enough-0123456789',
};

const LIVESTREAM_KEYS = [
  'livestreamId',
  'serverId',
  'serverName',
  'channelId',
  'title',
  'coverUrl',
  'viewerCount',
  'state',
  'startedAt',
  'endedAt',
  'createdAt',
  'updatedAt',
];
const REQUEST_KEYS = [
  'requestId',
  'serverId',
  'channelId',
  'applicantId',
  'title',
  'coverUrl',
  'status',
  'reviewedBy',
  'reviewedAt',
  'reason',
  'createdAt',
];
const HEARTBEAT_KEYS = ['livestreamId', 'viewerCount', 'nextHeartbeatSeconds', 'serverTime'];
const REPORT_KEYS = ['reportId', 'livestreamId', 'reporterId', 'reason', 'status', 'createdAt'];
const VIEWER_TOKEN_KEYS = [
  'token',
  'url',
  'roomName',
  'serverId',
  'channelId',
  'userId',
  'canPublish',
  'canSubscribe',
  'canPublishData',
  'canUpdateOwnMetadata',
  'expiresAt',
  'issuedAt',
  'iceServers',
];

function assertFields(object, expected) {
  assert.deepEqual(Object.keys(object).sort(), [...expected].sort());
}

function makeApp(db, clock) {
  return createApp({ db, now: clock.now, extraRoutes: [registerLivestreamRoutes] });
}

async function addMember(db, serverId, accountId, role = 'member') {
  await db
    .prepare(
      `INSERT INTO server_memberships (id, server_id, account_id, role, status, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'active', ?, ?)`,
    )
    .bind(uuidv7(), serverId, accountId, role, T0, T0)
    .run();
}

async function seedServer(db, ownerId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  await db
    .prepare(
      `INSERT INTO servers
         (id, owner_account_id, name, secret_hash, status, description, region,
          discovery_visible, livekit_url, ice_servers_json, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, '', NULL, ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      ownerId,
      overrides.name ?? 'Test Server',
      'a'.repeat(64),
      overrides.status ?? 'active',
      overrides.discoveryVisible ?? 1,
      overrides.livekitUrl === undefined ? 'wss://voice.example.com' : overrides.livekitUrl,
      overrides.iceServersJson ?? '[{"urls":["stun:stun.example.com:3478"]}]',
      T0,
      T0,
    )
    .run();
  if (overrides.ownerMembership !== false) await addMember(db, id, ownerId, 'owner');
  return id;
}

async function seedChannel(db, serverId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  await db
    .prepare(
      `INSERT INTO channels
         (id, server_id, name, description, visibility, whitelist_enabled, max_members,
          status, created_by_account_id, created_at, updated_at)
       VALUES (?, ?, ?, '', 'public', 0, 100, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      serverId,
      overrides.name ?? `ch-${id.slice(-6)}`,
      overrides.status ?? 'active',
      overrides.createdBy ?? null,
      T0,
      T0,
    )
    .run();
  return id;
}

async function seedLiveStream(db, params) {
  const {
    serverId,
    channelId,
    hostAccountId,
    approvedByAccountId = null,
    state = 'live',
    title = 'Live Stream',
    coverStorageKey = null,
    viewerCount = 0,
    heartbeatAt = null,
    expiresAt = null,
    startedAt = null,
    endedAt = null,
    createdAt = T0,
    updatedAt = T0,
    id = uuidv7(),
  } = params;
  const isApprovedLike = state === 'approved' || state === 'live';
  const approvedBy = isApprovedLike ? approvedByAccountId ?? hostAccountId ?? null : null;
  const approvedAt = isApprovedLike ? T0 : null;
  let hb = heartbeatAt;
  let exp = expiresAt;
  let started = startedAt;
  let ended = endedAt;
  if (state === 'live') {
    hb = hb ?? T0;
    exp = exp ?? '2026-12-25T08:00:45.000Z';
    started = started ?? T0;
  }
  if (state === 'ended') {
    hb = hb ?? T0;
    exp = exp ?? '2026-12-25T08:00:45.000Z';
    started = started ?? T0;
    ended = ended ?? '2026-12-25T08:01:00.000Z';
  }
  await db
    .prepare(
      `INSERT INTO live_streams
         (id, server_id, channel_id, request_id, host_account_id, title, cover_storage_key,
          viewer_count, state, approved_by_account_id, approved_at, heartbeat_at, expires_at,
          started_at, ended_at, created_at, updated_at)
       VALUES (?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      serverId,
      channelId,
      hostAccountId ?? null,
      title,
      coverStorageKey,
      viewerCount,
      state,
      approvedBy,
      approvedAt,
      hb,
      exp,
      started,
      ended,
      createdAt,
      updatedAt,
    )
    .run();
  return id;
}

/** Seeds accounts, sessions, server A, channel A and a member account. */
async function seedBasicWorld() {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const ownerId = await seedAccount(db, { now: T0 });
  const adminId = await seedAccount(db, { now: T0 });
  const memberId = await seedAccount(db, { now: T0 });
  const outsiderId = await seedAccount(db, { now: T0 });
  const ownerSession = await seedSession(db, ownerId, { now: T0 });
  const adminSession = await seedSession(db, adminId, { now: T0 });
  const memberSession = await seedSession(db, memberId, { now: T0 });
  const outsiderSession = await seedSession(db, outsiderId, { now: T0 });
  const serverId = await seedServer(db, ownerId, { name: 'Alice Voice' });
  await addMember(db, serverId, adminId, 'admin');
  await addMember(db, serverId, memberId, 'member');
  const channelId = await seedChannel(db, serverId);
  const app = makeApp(db, clock);
  return {
    db,
    clock,
    app,
    ownerId,
    adminId,
    memberId,
    outsiderId,
    ownerToken: ownerSession.token,
    adminToken: adminSession.token,
    memberToken: memberSession.token,
    outsiderToken: outsiderSession.token,
    serverId,
    channelId,
  };
}

async function createPendingRequest(world, overrides = {}) {
  const token = overrides.token ?? world.memberToken;
  const response = await makeRequest(
    world.app,
    'POST',
    overrides.path ?? `/v1/servers/${world.serverId}/livestream-requests`,
    {
      token,
      headers: { 'Idempotency-Key': overrides.key ?? uuidv7() },
      body: {
        channelId: overrides.channelId ?? world.channelId,
        title: overrides.title ?? 'Live Coding',
      },
    },
  );
  const body = await readJson(response);
  assert.equal(response.status, 201, JSON.stringify(body));
  return body;
}

function decodeJwtPart(part) {
  return JSON.parse(Buffer.from(part, 'base64url').toString('utf8'));
}

// ---------------------------------------------------------------------------
// Public directory
// ---------------------------------------------------------------------------

test('public directory lists only live, unexpired streams on discoverable active servers with cursor pagination', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const ownerA = await seedAccount(db, { now: T0 });
  const ownerB = await seedAccount(db, { now: T0 });
  const ownerC = await seedAccount(db, { now: T0 });
  const serverA = await seedServer(db, ownerA, { name: 'Server A' });
  const serverHidden = await seedServer(db, ownerB, { name: 'Hidden Server', discoveryVisible: 0 });
  const serverSuspended = await seedServer(db, ownerC, { name: 'Suspended Server', status: 'suspended' });
  const channelA = await seedChannel(db, serverA);
  const channelHidden = await seedChannel(db, serverHidden);
  const channelSuspended = await seedChannel(db, serverSuspended);

  const live1 = await seedLiveStream(db, {
    serverId: serverA, channelId: channelA, hostAccountId: ownerA, title: 'Live One',
    heartbeatAt: '2026-12-25T08:00:03.000Z', expiresAt: '2026-12-25T08:01:00.000Z',
  });
  const live2 = await seedLiveStream(db, {
    serverId: serverA, channelId: channelA, hostAccountId: ownerA, title: 'Live Two',
    heartbeatAt: '2026-12-25T08:00:02.000Z', expiresAt: '2026-12-25T08:01:00.000Z',
  });
  const live3 = await seedLiveStream(db, {
    serverId: serverA, channelId: channelA, hostAccountId: ownerA, title: 'Live Three',
    heartbeatAt: '2026-12-25T08:00:01.000Z', expiresAt: '2026-12-25T08:01:00.000Z',
  });
  await seedLiveStream(db, { serverId: serverA, channelId: channelA, hostAccountId: ownerA, state: 'approved' });
  await seedLiveStream(db, { serverId: serverA, channelId: channelA, hostAccountId: ownerA, state: 'ended' });
  await seedLiveStream(db, {
    serverId: serverA, channelId: channelA, hostAccountId: ownerA, state: 'live',
    title: 'Expired Live', heartbeatAt: '2026-12-25T07:00:00.000Z', expiresAt: '2026-12-25T07:05:00.000Z',
  });
  await seedLiveStream(db, { serverId: serverHidden, channelId: channelHidden, hostAccountId: ownerB, title: 'Hidden Live' });
  await seedLiveStream(db, { serverId: serverSuspended, channelId: channelSuspended, hostAccountId: ownerC, title: 'Suspended Live' });

  const app = makeApp(db, clock);

  const first = await makeRequest(app, 'GET', '/v1/livestreams?limit=2');
  assert.equal(first.status, 200);
  const page1 = await readJson(first);
  assertFields(page1, ['items', 'nextCursor', 'hasMore']);
  assert.equal(page1.hasMore, true);
  assert.equal(typeof page1.nextCursor, 'string');
  assert.equal(page1.items.length, 2);
  assert.deepEqual(page1.items.map((i) => i.livestreamId), [live1, live2]);
  for (const item of page1.items) {
    assertFields(item, LIVESTREAM_KEYS);
    assert.equal(item.serverName, 'Server A');
    assert.equal(item.state, 'live');
  }

  const second = await makeRequest(app, 'GET', `/v1/livestreams?limit=2&cursor=${page1.nextCursor}`);
  assert.equal(second.status, 200);
  const page2 = await readJson(second);
  assert.equal(page2.hasMore, false);
  assert.equal(page2.nextCursor, null);
  assert.deepEqual(page2.items.map((i) => i.livestreamId), [live3]);

  // Default limit returns all three public entries.
  const all = await readJson(await makeRequest(app, 'GET', '/v1/livestreams'));
  assert.equal(all.items.length, 3);
  assert.equal(all.hasMore, false);
  assert.equal(all.nextCursor, null);

  // Invalid cursors and cursor reuse from another scope are rejected.
  const badCursor = await makeRequest(app, 'GET', '/v1/livestreams?cursor=not-a-cursor!');
  assert.equal(badCursor.status, 400);
  assert.equal((await readJson(badCursor)).error.code, 'validation_error');

  const forged = await makeRequest(app, 'GET', '/v1/livestreams?cursor=eyJ2IjoxLCJzY29wZSI6Im90aGVyIn0');
  assert.equal(forged.status, 400);
  assert.equal((await readJson(forged)).error.code, 'bad_request');
});

test('get livestream returns public metadata or 404 for non-public/nonexistent entries', async () => {
  const world = await seedBasicWorld();
  const liveId = await seedLiveStream(world.db, {
    serverId: world.serverId, channelId: world.channelId, hostAccountId: world.memberId,
    title: 'Public Live', coverStorageKey: 'https://cdn.example.com/cover.webp', viewerCount: 5,
  });
  const approvedId = await seedLiveStream(world.db, {
    serverId: world.serverId, channelId: world.channelId, hostAccountId: world.memberId, state: 'approved',
  });
  const endedId = await seedLiveStream(world.db, {
    serverId: world.serverId, channelId: world.channelId, hostAccountId: world.memberId, state: 'ended',
  });

  const ok = await makeRequest(world.app, 'GET', `/v1/livestreams/${liveId}`);
  assert.equal(ok.status, 200);
  const body = await readJson(ok);
  assertFields(body, LIVESTREAM_KEYS);
  assert.equal(body.livestreamId, liveId);
  assert.equal(body.serverId, world.serverId);
  assert.equal(body.serverName, 'Alice Voice');
  assert.equal(body.channelId, world.channelId);
  assert.equal(body.title, 'Public Live');
  assert.equal(body.coverUrl, 'https://cdn.example.com/cover.webp');
  assert.equal(body.viewerCount, 5);
  assert.equal(body.state, 'live');
  assert.equal(body.startedAt, T0);
  assert.equal(body.endedAt, null);

  for (const missing of [uuidv7(), approvedId, endedId]) {
    const response = await makeRequest(world.app, 'GET', `/v1/livestreams/${missing}`);
    assert.equal(response.status, 404);
    assert.equal((await readJson(response)).error.code, 'not_found');
  }

  const invalid = await makeRequest(world.app, 'GET', '/v1/livestreams/not-a-uuid');
  assert.equal(invalid.status, 400);
  const invalidBody = await readJson(invalid);
  assert.equal(invalidBody.error.code, 'validation_error');
  assert.equal(invalidBody.error.details.field, 'path.livestreamId');
});

// ---------------------------------------------------------------------------
// Member applications
// ---------------------------------------------------------------------------

test('server members can apply to stream; non-members, cross-server channels and invalid input are rejected', async () => {
  const world = await seedBasicWorld();
  const { app, db, memberToken, outsiderToken, serverId, channelId } = world;

  const response = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: 'Live Coding', coverUrl: 'https://cdn.example.com/live.webp' },
  });
  assert.equal(response.status, 201);
  const body = await readJson(response);
  assertFields(body, REQUEST_KEYS);
  assert.equal(body.serverId, serverId);
  assert.equal(body.channelId, channelId);
  assert.equal(body.applicantId, world.memberId);
  assert.equal(body.title, 'Live Coding');
  assert.equal(body.coverUrl, 'https://cdn.example.com/live.webp');
  assert.equal(body.status, 'pending');
  assert.equal(body.reviewedBy, null);
  assert.equal(body.reviewedAt, null);
  assert.equal(body.reason, null);
  assert.equal(body.createdAt, T0);

  const row = await db.prepare('SELECT * FROM livestream_requests WHERE id = ?').bind(body.requestId).first();
  assert.equal(row.status, 'pending');
  assert.equal(row.applicant_account_id, world.memberId);
  assert.equal(row.cover_storage_key, 'https://cdn.example.com/live.webp');
  const audit = await db
    .prepare("SELECT action, target_type, target_id, server_id, result FROM audit_logs WHERE target_id = ?")
    .bind(body.requestId)
    .first();
  assert.equal(audit.action, 'livestream_request.create');
  assert.equal(audit.target_type, 'livestream_request');
  assert.equal(audit.server_id, serverId);
  assert.equal(audit.result, 'success');

  // Owners/admins are server members too.
  const ownerApply = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: world.ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: 'Owner Stream' },
  });
  assert.equal(ownerApply.status, 201);
  assert.equal((await readJson(ownerApply)).coverUrl, null);

  // Non-member is forbidden.
  const outsider = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: outsiderToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: 'Nope' },
  });
  assert.equal(outsider.status, 403);
  assert.equal((await readJson(outsider)).error.code, 'forbidden');

  // No session -> unauthorized.
  const anon = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: 'Nope' },
  });
  assert.equal(anon.status, 401);
  assert.equal((await readJson(anon)).error.code, 'unauthorized');

  // Channel belonging to a different server is rejected (cross-server substitution).
  const ownerB = await seedAccount(db, { now: T0 });
  const serverB = await seedServer(db, ownerB, { name: 'Server B' });
  const channelB = await seedChannel(db, serverB);
  const crossChannel = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId: channelB, title: 'Cross' },
  });
  assert.equal(crossChannel.status, 404);
  assert.equal((await readJson(crossChannel)).error.code, 'not_found');

  // Member of A cannot apply on server B.
  const crossServer = await makeRequest(app, 'POST', `/v1/servers/${serverB}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId: channelB, title: 'Cross Server' },
  });
  assert.equal(crossServer.status, 403);
  assert.equal((await readJson(crossServer)).error.code, 'forbidden');

  // Unknown channel.
  const unknownChannel = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId: uuidv7(), title: 'Unknown' },
  });
  assert.equal(unknownChannel.status, 404);

  // Validation failures.
  const badTitle = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: 'x'.repeat(121) },
  });
  assert.equal(badTitle.status, 400);
  const badTitleBody = await readJson(badTitle);
  assert.equal(badTitleBody.error.code, 'validation_error');
  assert.equal(badTitleBody.error.details.field, 'body.title');

  const emptyTitle = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: '' },
  });
  assert.equal(emptyTitle.status, 400);

  const badCover = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: 'Ok', coverUrl: 'http://insecure.example.com/c.png' },
  });
  assert.equal(badCover.status, 400);
  assert.equal((await readJson(badCover)).error.details.field, 'body.coverUrl');

  const unknownField = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: 'Ok', role: 'owner' },
  });
  assert.equal(unknownField.status, 400);
  assert.equal((await readJson(unknownField)).error.code, 'validation_error');

  const missingChannel = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { title: 'No Channel' },
  });
  assert.equal(missingChannel.status, 400);
  assert.equal((await readJson(missingChannel)).error.details.field, 'body.channelId');

  const invalidServer = await makeRequest(app, 'POST', `/v1/servers/not-uuid/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { channelId, title: 'Bad Server' },
  });
  assert.equal(invalidServer.status, 400);
  assert.equal((await readJson(invalidServer)).error.details.field, 'path.serverId');
});

test('livestream request creation is idempotent per key and rejects key reuse with a different payload', async () => {
  const world = await seedBasicWorld();
  const { app, db, memberToken, serverId, channelId } = world;
  const key = uuidv7();
  const payload = { channelId, title: 'Idempotent Stream', coverUrl: null };

  const first = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': key },
    body: payload,
  });
  assert.equal(first.status, 201);
  const firstBody = await readJson(first);

  const replay = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': key },
    body: payload,
  });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), firstBody);

  const rows = await db.prepare('SELECT COUNT(*) AS n FROM livestream_requests').first();
  assert.equal(rows.n, 1);

  const conflict = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': key },
    body: { channelId, title: 'Different Payload' },
  });
  assert.equal(conflict.status, 409);
  assert.equal((await readJson(conflict)).error.code, 'idempotency_conflict');

  const missingKey = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    body: payload,
  });
  assert.equal(missingKey.status, 400);
  assert.equal((await readJson(missingKey)).error.code, 'bad_request');

  const badKey = await makeRequest(app, 'POST', `/v1/servers/${serverId}/livestream-requests`, {
    token: memberToken,
    headers: { 'Idempotency-Key': 'not-a-uuid' },
    body: payload,
  });
  assert.equal(badKey.status, 400);
  assert.equal((await readJson(badKey)).error.code, 'bad_request');
});

// ---------------------------------------------------------------------------
// Request listing and permissions
// ---------------------------------------------------------------------------

test('livestream request listing is owner/admin only, paginated, filterable and server-scoped', async () => {
  const world = await seedBasicWorld();
  const { app, db, serverId, channelId, ownerToken, adminToken, memberToken, outsiderToken } = world;

  const created = [];
  for (let i = 0; i < 3; i += 1) {
    world.clock.advance(1);
    created.push(await createPendingRequest(world, { title: `Request ${i + 1}`, channelId }));
  }
  // Approve the middle request so status filtering has data.
  const decide = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${created[1].requestId}/decision`,
    {
      token: ownerToken,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { approved: true },
    },
  );
  assert.equal(decide.status, 200);

  const ownerList = await makeRequest(app, 'GET', `/v1/servers/${serverId}/livestream-requests`, {
    token: ownerToken,
  });
  assert.equal(ownerList.status, 200);
  const ownerPage = await readJson(ownerList);
  assertFields(ownerPage, ['items', 'nextCursor', 'hasMore']);
  assert.equal(ownerPage.items.length, 3);
  assert.deepEqual(
    ownerPage.items.map((r) => r.requestId),
    [created[2].requestId, created[1].requestId, created[0].requestId],
  );
  for (const item of ownerPage.items) assertFields(item, REQUEST_KEYS);
  assert.equal(ownerPage.hasMore, false);
  assert.equal(ownerPage.nextCursor, null);

  // Admin can list too.
  const adminList = await makeRequest(app, 'GET', `/v1/servers/${serverId}/livestream-requests`, {
    token: adminToken,
  });
  assert.equal(adminList.status, 200);
  assert.equal((await readJson(adminList)).items.length, 3);

  // Status filter (optional query parameter).
  const pending = await readJson(
    await makeRequest(app, 'GET', `/v1/servers/${serverId}/livestream-requests?status=pending&limit=1`, {
      token: ownerToken,
    }),
  );
  assert.equal(pending.hasMore, true);
  assert.equal(pending.items.length, 1);
  assert.equal(pending.items[0].requestId, created[2].requestId);
  assert.equal(pending.items[0].status, 'pending');
  const pendingPage2 = await readJson(
    await makeRequest(
      app,
      'GET',
      `/v1/servers/${serverId}/livestream-requests?status=pending&limit=1&cursor=${pending.nextCursor}`,
      { token: ownerToken },
    ),
  );
  assert.equal(pendingPage2.hasMore, false);
  assert.equal(pendingPage2.items[0].requestId, created[0].requestId);

  // Cursor is scoped to the query: reusing a pending cursor for approved fails.
  const crossScope = await makeRequest(
    app,
    'GET',
    `/v1/servers/${serverId}/livestream-requests?status=approved&cursor=${pending.nextCursor}`,
    { token: ownerToken },
  );
  assert.equal(crossScope.status, 400);
  assert.equal((await readJson(crossScope)).error.code, 'bad_request');

  const approvedFilter = await readJson(
    await makeRequest(app, 'GET', `/v1/servers/${serverId}/livestream-requests?status=approved`, {
      token: ownerToken,
    }),
  );
  assert.equal(approvedFilter.items.length, 1);
  assert.equal(approvedFilter.items[0].requestId, created[1].requestId);

  const badStatus = await makeRequest(app, 'GET', `/v1/servers/${serverId}/livestream-requests?status=weird`, {
    token: ownerToken,
  });
  assert.equal(badStatus.status, 400);
  assert.equal((await readJson(badStatus)).error.code, 'validation_error');

  // Plain members, outsiders and anonymous callers are denied.
  for (const token of [memberToken, outsiderToken]) {
    const denied = await makeRequest(app, 'GET', `/v1/servers/${serverId}/livestream-requests`, { token });
    assert.equal(denied.status, 403);
    assert.equal((await readJson(denied)).error.code, 'forbidden');
  }
  const anon = await makeRequest(app, 'GET', `/v1/servers/${serverId}/livestream-requests`);
  assert.equal(anon.status, 401);

  // Other servers stay isolated.
  const ownerB = await seedAccount(db, { now: T0 });
  await seedServer(db, ownerB, { name: 'Other Server' });
  const ownerBSession = await seedSession(db, ownerB, { now: T0 });
  const crossList = await makeRequest(app, 'GET', `/v1/servers/${serverId}/livestream-requests`, {
    token: ownerBSession.token,
  });
  assert.equal(crossList.status, 403);

  // Unknown server id -> 404.
  const unknownServer = await makeRequest(app, 'GET', `/v1/servers/${uuidv7()}/livestream-requests`, {
    token: ownerToken,
  });
  assert.equal(unknownServer.status, 404);
  assert.equal((await readJson(unknownServer)).error.code, 'not_found');
});

// ---------------------------------------------------------------------------
// Decisions
// ---------------------------------------------------------------------------

test('owner approval creates an approved live_streams entry and returns the decision result', async () => {
  const world = await seedBasicWorld();
  const { app, db, serverId, channelId, ownerToken, ownerId, memberId } = world;
  const request = await createPendingRequest(world, {
    title: 'Member Title',
    channelId,
  });

  const key = uuidv7();
  const decisionPayload = {
    approved: true,
    title: 'Owner Title',
    coverUrl: 'https://cdn.example.com/owner.webp',
    reason: 'approved for broadcast',
  };
  const response = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${request.requestId}/decision`,
    { token: ownerToken, headers: { 'Idempotency-Key': key }, body: decisionPayload },
  );
  assert.equal(response.status, 200);
  const body = await readJson(response);
  assertFields(body, ['request', 'livestream']);
  assertFields(body.request, REQUEST_KEYS);
  assertFields(body.livestream, LIVESTREAM_KEYS);

  assert.equal(body.request.requestId, request.requestId);
  assert.equal(body.request.status, 'approved');
  assert.equal(body.request.reviewedBy, ownerId);
  assert.equal(body.request.reviewedAt, T0);
  assert.equal(body.request.reason, 'approved for broadcast');
  assert.equal(body.request.title, 'Member Title');

  assert.equal(body.livestream.serverId, serverId);
  assert.equal(body.livestream.serverName, 'Alice Voice');
  assert.equal(body.livestream.channelId, channelId);
  assert.equal(body.livestream.title, 'Owner Title');
  assert.equal(body.livestream.coverUrl, 'https://cdn.example.com/owner.webp');
  assert.equal(body.livestream.state, 'approved');
  assert.equal(body.livestream.viewerCount, 0);
  assert.equal(body.livestream.startedAt, null);
  assert.equal(body.livestream.endedAt, null);
  assert.equal(body.livestream.createdAt, T0);

  const streamRow = await db
    .prepare('SELECT * FROM live_streams WHERE id = ?')
    .bind(body.livestream.livestreamId)
    .first();
  assert.equal(streamRow.state, 'approved');
  assert.equal(streamRow.request_id, request.requestId);
  assert.equal(streamRow.approved_by_account_id, ownerId);
  assert.equal(streamRow.approved_at, T0);
  assert.equal(streamRow.host_account_id, memberId);
  assert.equal(streamRow.title, 'Owner Title');
  assert.equal(streamRow.cover_storage_key, 'https://cdn.example.com/owner.webp');
  assert.equal(streamRow.heartbeat_at, null);

  const requestRow = await db
    .prepare('SELECT * FROM livestream_requests WHERE id = ?')
    .bind(request.requestId)
    .first();
  assert.equal(requestRow.status, 'approved');
  assert.equal(requestRow.reviewed_by_account_id, ownerId);
  assert.equal(requestRow.reviewed_at, T0);
  assert.equal(requestRow.reason, 'approved for broadcast');

  const audit = await db
    .prepare(
      `SELECT action, target_type, target_id, result FROM audit_logs
        WHERE target_id = ? AND action = 'livestream_request.approve'`,
    )
    .bind(request.requestId)
    .first();
  assert.equal(audit.action, 'livestream_request.approve');
  assert.equal(audit.target_type, 'livestream_request');
  assert.equal(audit.result, 'success');

  // Idempotent replay returns the stored decision result.
  const replay = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${request.requestId}/decision`,
    { token: ownerToken, headers: { 'Idempotency-Key': key }, body: decisionPayload },
  );
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), body);

  // Same key with a different payload is an idempotency conflict.
  const keyConflict = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${request.requestId}/decision`,
    { token: ownerToken, headers: { 'Idempotency-Key': key }, body: { approved: false } },
  );
  assert.equal(keyConflict.status, 409);
  assert.equal((await readJson(keyConflict)).error.code, 'idempotency_conflict');

  // A second decision with a new key on a non-pending request is a conflict.
  const again = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${request.requestId}/decision`,
    { token: ownerToken, headers: { 'Idempotency-Key': uuidv7() }, body: { approved: true } },
  );
  assert.equal(again.status, 409);
  assert.equal((await readJson(again)).error.code, 'conflict');

  const streams = await db.prepare('SELECT COUNT(*) AS n FROM live_streams').first();
  assert.equal(streams.n, 1);
});

test('rejection records reason/reviewer, creates no livestream, and admins may decide', async () => {
  const world = await seedBasicWorld();
  const { app, db, serverId, adminToken, adminId, ownerToken } = world;

  const toReject = await createPendingRequest(world, { title: 'Reject Me' });
  const reject = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${toReject.requestId}/decision`,
    {
      token: adminToken,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { approved: false, reason: 'not allowed' },
    },
  );
  assert.equal(reject.status, 200);
  const rejected = await readJson(reject);
  assertFields(rejected, ['request', 'livestream']);
  assert.equal(rejected.livestream, null);
  assertFields(rejected.request, REQUEST_KEYS);
  assert.equal(rejected.request.status, 'rejected');
  assert.equal(rejected.request.reason, 'not allowed');
  assert.equal(rejected.request.reviewedBy, adminId);
  assert.equal(rejected.request.reviewedAt, T0);
  const streamCount = await db
    .prepare('SELECT COUNT(*) AS n FROM live_streams WHERE request_id = ?')
    .bind(toReject.requestId)
    .first();
  assert.equal(streamCount.n, 0);
  const audit = await db
    .prepare(
      `SELECT action FROM audit_logs
        WHERE target_id = ? AND action = 'livestream_request.reject'`,
    )
    .bind(toReject.requestId)
    .first();
  assert.equal(audit.action, 'livestream_request.reject');

  // A rejected request cannot be approved later.
  const afterReject = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${toReject.requestId}/decision`,
    { token: ownerToken, headers: { 'Idempotency-Key': uuidv7() }, body: { approved: true } },
  );
  assert.equal(afterReject.status, 409);
  assert.equal((await readJson(afterReject)).error.code, 'conflict');

  // Admin can also approve.
  const toApprove = await createPendingRequest(world, { title: 'Approve By Admin' });
  const approve = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${toApprove.requestId}/decision`,
    {
      token: adminToken,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { approved: true },
    },
  );
  assert.equal(approve.status, 200);
  const approved = await readJson(approve);
  assert.equal(approved.request.status, 'approved');
  assert.equal(approved.request.reviewedBy, adminId);
  assert.equal(approved.livestream.state, 'approved');
  assert.equal(approved.livestream.title, 'Approve By Admin');
  assert.equal(approved.livestream.coverUrl, null);
});

test('decision enforces role matrix, cross-server isolation and request validation', async () => {
  const world = await seedBasicWorld();
  const { app, db, serverId, memberToken, outsiderToken, ownerToken } = world;
  const request = await createPendingRequest(world);

  const path = `/v1/servers/${serverId}/livestream-requests/${request.requestId}/decision`;

  // Plain member and outsider are forbidden.
  for (const token of [memberToken, outsiderToken]) {
    const denied = await makeRequest(app, 'POST', path, {
      token,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { approved: true },
    });
    assert.equal(denied.status, 403);
    assert.equal((await readJson(denied)).error.code, 'forbidden');
  }
  const anon = await makeRequest(app, 'POST', path, {
    headers: { 'Idempotency-Key': uuidv7() },
    body: { approved: true },
  });
  assert.equal(anon.status, 401);

  // Cross-server requestId: owner of server B on server B path with server A's request -> 404.
  const ownerB = await seedAccount(db, { now: T0 });
  const serverB = await seedServer(db, ownerB, { name: 'Server B' });
  const channelB = await seedChannel(db, serverB);
  const ownerBSession = await seedSession(db, ownerB, { now: T0 });
  const cross = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverB}/livestream-requests/${request.requestId}/decision`,
    { token: ownerBSession.token, headers: { 'Idempotency-Key': uuidv7() }, body: { approved: true } },
  );
  assert.equal(cross.status, 404);
  assert.equal((await readJson(cross)).error.code, 'not_found');

  // Owner of B cannot decide on server A at all.
  const wrongServer = await makeRequest(app, 'POST', path, {
    token: ownerBSession.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { approved: true },
  });
  assert.equal(wrongServer.status, 403);

  // Unknown requestId on own server -> 404.
  const unknown = await makeRequest(
    app,
    'POST',
    `/v1/servers/${serverId}/livestream-requests/${uuidv7()}/decision`,
    { token: ownerToken, headers: { 'Idempotency-Key': uuidv7() }, body: { approved: true } },
  );
  assert.equal(unknown.status, 404);

  // Validation failures.
  const missingApproved = await makeRequest(app, 'POST', path, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { title: 'No approved flag' },
  });
  assert.equal(missingApproved.status, 400);
  const missingBody = await readJson(missingApproved);
  assert.equal(missingBody.error.code, 'validation_error');
  assert.equal(missingBody.error.details.field, 'body.approved');

  const nonBoolean = await makeRequest(app, 'POST', path, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { approved: 'yes' },
  });
  assert.equal(nonBoolean.status, 400);

  const longTitle = await makeRequest(app, 'POST', path, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { approved: true, title: 'x'.repeat(121) },
  });
  assert.equal(longTitle.status, 400);
  assert.equal((await readJson(longTitle)).error.details.field, 'body.title');

  const badCover = await makeRequest(app, 'POST', path, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { approved: true, coverUrl: 'ftp://example.com/a.png' },
  });
  assert.equal(badCover.status, 400);
  assert.equal((await readJson(badCover)).error.details.field, 'body.coverUrl');

  const longReason = await makeRequest(app, 'POST', path, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { approved: false, reason: 'r'.repeat(281) },
  });
  assert.equal(longReason.status, 400);

  const unknownField = await makeRequest(app, 'POST', path, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { approved: true, status: 'approved' },
  });
  assert.equal(unknownField.status, 400);

  const missingKey = await makeRequest(app, 'POST', path, {
    token: ownerToken,
    body: { approved: true },
  });
  assert.equal(missingKey.status, 400);
  assert.equal((await readJson(missingKey)).error.code, 'bad_request');

  // Input errors must not have mutated the pending request.
  const row = await db
    .prepare('SELECT status FROM livestream_requests WHERE id = ?')
    .bind(request.requestId)
    .first();
  assert.equal(row.status, 'pending');
  void channelB;
});

// ---------------------------------------------------------------------------
// Heartbeat
// ---------------------------------------------------------------------------

test('heartbeat transitions approved->live for host token and updates viewerCount for the streamer session', async () => {
  const world = await seedBasicWorld();
  const { app, db, clock, serverId, channelId, memberId, ownerId, ownerToken, memberToken } = world;
  const streamId = await seedLiveStream(db, {
    serverId,
    channelId,
    hostAccountId: memberId,
    approvedByAccountId: ownerId,
    state: 'approved',
  });
  const host = await issueHostToken({ db, now: clock.now }, serverId);

  // Host token heartbeat on an approved stream starts it.
  const start = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/heartbeat`, {
    token: host.token,
    body: { viewerCount: 7 },
  });
  assert.equal(start.status, 200);
  const startBody = await readJson(start);
  assertFields(startBody, HEARTBEAT_KEYS);
  assert.equal(startBody.livestreamId, streamId);
  assert.equal(startBody.viewerCount, 7);
  assert.equal(startBody.nextHeartbeatSeconds, 15);
  assert.equal(startBody.serverTime, T0);

  let row = await db.prepare('SELECT * FROM live_streams WHERE id = ?').bind(streamId).first();
  assert.equal(row.state, 'live');
  assert.equal(row.heartbeat_at, T0);
  assert.equal(row.expires_at, '2026-12-25T08:00:45.000Z');
  assert.equal(row.started_at, T0);
  assert.equal(row.viewer_count, 7);
  assert.equal(row.updated_at, T0);

  const auditsAfterStart = await db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE target_id = ? AND action = 'livestream.start'")
    .bind(streamId)
    .first();
  assert.equal(auditsAfterStart.n, 1);

  // Streamer's own session can heartbeat a live stream; viewerCount changes.
  clock.advance(15);
  const second = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/heartbeat`, {
    token: memberToken,
    body: { viewerCount: 12 },
  });
  assert.equal(second.status, 200);
  const secondBody = await readJson(second);
  assertFields(secondBody, HEARTBEAT_KEYS);
  assert.equal(secondBody.viewerCount, 12);
  assert.equal(secondBody.serverTime, '2026-12-25T08:00:15.000Z');

  row = await db.prepare('SELECT * FROM live_streams WHERE id = ?').bind(streamId).first();
  assert.equal(row.state, 'live');
  assert.equal(row.heartbeat_at, '2026-12-25T08:00:15.000Z');
  assert.equal(row.expires_at, '2026-12-25T08:01:00.000Z');
  assert.equal(row.started_at, T0);
  assert.equal(row.viewer_count, 12);

  // No body keeps the existing viewer count.
  clock.advance(15);
  const third = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/heartbeat`, {
    token: memberToken,
  });
  assert.equal(third.status, 200);
  assert.equal((await readJson(third)).viewerCount, 12);

  // Only the first transition is audited.
  const auditsAfterMore = await db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE target_id = ? AND action = 'livestream.start'")
    .bind(streamId)
    .first();
  assert.equal(auditsAfterMore.n, 1);

  // Owner's session is not the streamer -> forbidden.
  const ownerDenied = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/heartbeat`, {
    token: ownerToken,
    body: { viewerCount: 1 },
  });
  assert.equal(ownerDenied.status, 403);
  assert.equal((await readJson(ownerDenied)).error.code, 'forbidden');

  // Anonymous -> unauthorized.
  const anon = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/heartbeat`, {
    body: { viewerCount: 1 },
  });
  assert.equal(anon.status, 401);
  assert.equal((await readJson(anon)).error.code, 'unauthorized');

  // Host token bound to another server -> unauthorized.
  const ownerB = await seedAccount(db, { now: T0 });
  const serverB = await seedServer(db, ownerB, { name: 'Server B' });
  const hostB = await issueHostToken({ db, now: clock.now }, serverB);
  const crossHost = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/heartbeat`, {
    token: hostB.token,
    body: { viewerCount: 1 },
  });
  assert.equal(crossHost.status, 401);
  assert.equal((await readJson(crossHost)).error.code, 'unauthorized');

  // Unknown livestream -> 404.
  const unknown = await makeRequest(app, 'POST', `/v1/livestreams/${uuidv7()}/heartbeat`, {
    token: host.token,
  });
  assert.equal(unknown.status, 404);
  assert.equal((await readJson(unknown)).error.code, 'not_found');
});

test('heartbeat rejects terminal/non-startable states with conflict and validates viewerCount', async () => {
  const world = await seedBasicWorld();
  const { app, db, clock, serverId, channelId, memberId } = world;
  const host = await issueHostToken({ db, now: clock.now }, serverId);

  const ended = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'ended' });
  const offline = await seedLiveStream(db, {
    serverId, channelId, hostAccountId: memberId, state: 'offline',
    heartbeatAt: '2026-12-25T07:00:00.000Z', expiresAt: '2026-12-25T07:05:00.000Z',
  });
  const rejected = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'rejected' });
  const requested = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'requested' });
  const live = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'live' });

  for (const streamId of [ended, offline, rejected, requested]) {
    const response = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/heartbeat`, {
      token: host.token,
      body: { viewerCount: 1 },
    });
    assert.equal(response.status, 409, `stream ${streamId} should conflict`);
    assert.equal((await readJson(response)).error.code, 'conflict');
  }
  // Terminal states were not mutated.
  const stillEnded = await db.prepare('SELECT state FROM live_streams WHERE id = ?').bind(ended).first();
  assert.equal(stillEnded.state, 'ended');

  // Validation of the optional heartbeat body.
  for (const body of [{ viewerCount: -1 }, { viewerCount: '3' }, { viewerCount: 1.5 }, { viewerCount: 1_000_001 }]) {
    const response = await makeRequest(app, 'POST', `/v1/livestreams/${live}/heartbeat`, {
      token: host.token,
      body,
    });
    assert.equal(response.status, 400);
    assert.equal((await readJson(response)).error.code, 'validation_error');
  }
  const extraField = await makeRequest(app, 'POST', `/v1/livestreams/${live}/heartbeat`, {
    token: host.token,
    body: { viewerCount: 1, state: 'ended' },
  });
  assert.equal(extraField.status, 400);
  assert.equal((await readJson(extraField)).error.code, 'validation_error');
});

// ---------------------------------------------------------------------------
// End
// ---------------------------------------------------------------------------

test('ending a livestream is authorized for host/streamer and idempotent', async () => {
  const world = await seedBasicWorld();
  const { app, db, clock, serverId, channelId, memberToken, ownerToken, memberId } = world;
  const host = await issueHostToken({ db, now: clock.now }, serverId);

  const liveId = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'live' });
  const end = await makeRequest(app, 'POST', `/v1/livestreams/${liveId}/end`, { token: memberToken });
  assert.equal(end.status, 204);
  assert.equal(await end.text(), '');
  let row = await db.prepare('SELECT * FROM live_streams WHERE id = ?').bind(liveId).first();
  assert.equal(row.state, 'ended');
  assert.equal(row.ended_at, T0);
  assert.equal(row.updated_at, T0);

  const audit = await db
    .prepare("SELECT action, target_type, target_id FROM audit_logs WHERE target_id = ?")
    .bind(liveId)
    .first();
  assert.equal(audit.action, 'livestream.end');
  assert.equal(audit.target_type, 'live_stream');

  // Repeating end later is idempotent and preserves ended_at.
  clock.advance(30);
  const repeat = await makeRequest(app, 'POST', `/v1/livestreams/${liveId}/end`, { token: memberToken });
  assert.equal(repeat.status, 204);
  row = await db.prepare('SELECT * FROM live_streams WHERE id = ?').bind(liveId).first();
  assert.equal(row.state, 'ended');
  assert.equal(row.ended_at, T0);
  const audits = await db.prepare('SELECT COUNT(*) AS n FROM audit_logs WHERE target_id = ?').bind(liveId).first();
  assert.equal(audits.n, 1);

  // Host token can end an approved stream.
  const approvedId = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'approved' });
  const endApproved = await makeRequest(app, 'POST', `/v1/livestreams/${approvedId}/end`, { token: host.token });
  assert.equal(endApproved.status, 204);
  row = await db.prepare('SELECT state, ended_at FROM live_streams WHERE id = ?').bind(approvedId).first();
  assert.equal(row.state, 'ended');
  assert.equal(row.ended_at, '2026-12-25T08:00:30.000Z');

  // Permissions.
  const otherLive = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'live' });
  const nonStreamer = await makeRequest(app, 'POST', `/v1/livestreams/${otherLive}/end`, { token: ownerToken });
  assert.equal(nonStreamer.status, 403);
  assert.equal((await readJson(nonStreamer)).error.code, 'forbidden');

  const anon = await makeRequest(app, 'POST', `/v1/livestreams/${otherLive}/end`);
  assert.equal(anon.status, 401);

  const ownerB = await seedAccount(db, { now: T0 });
  const serverB = await seedServer(db, ownerB, { name: 'Server B' });
  const hostB = await issueHostToken({ db, now: clock.now }, serverB);
  const wrongHost = await makeRequest(app, 'POST', `/v1/livestreams/${otherLive}/end`, { token: hostB.token });
  assert.equal(wrongHost.status, 401);

  const outsiderVisitor = await seedAccount(db, { now: T0 });
  const outsiderSession = await seedSession(db, outsiderVisitor, { now: T0 });
  const outsider = await makeRequest(app, 'POST', `/v1/livestreams/${otherLive}/end`, {
    token: outsiderSession.token,
  });
  assert.equal(outsider.status, 403);

  const unknown = await makeRequest(app, 'POST', `/v1/livestreams/${uuidv7()}/end`, { token: host.token });
  assert.equal(unknown.status, 404);
  assert.equal((await readJson(unknown)).error.code, 'not_found');
});

// ---------------------------------------------------------------------------
// Viewer token
// ---------------------------------------------------------------------------

test('viewer-token issues a verifiable viewer-only LiveKit JWT for live streams', async () => {
  const world = await seedBasicWorld();
  const { app, db, serverId, channelId, memberId, memberToken } = world;
  const streamId = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'live' });

  const key = uuidv7();
  const response = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/viewer-token`, {
    token: memberToken,
    headers: { 'Idempotency-Key': key },
    env: LIVEKIT_ENV,
  });
  assert.equal(response.status, 200);
  const body = await readJson(response);
  assertFields(body, VIEWER_TOKEN_KEYS);

  const roomName = `srv-${serverId}-chn-${channelId}`;
  assert.equal(body.url, 'wss://voice.example.com');
  assert.equal(body.roomName, roomName);
  assert.equal(body.serverId, serverId);
  assert.equal(body.channelId, channelId);
  assert.equal(body.userId, memberId);
  assert.equal(body.canPublish, false);
  assert.equal(body.canSubscribe, true);
  assert.equal(body.canPublishData, false);
  assert.equal(body.canUpdateOwnMetadata, false);
  assert.equal(body.issuedAt, T0);
  assert.equal(body.expiresAt, '2026-12-25T08:10:00.000Z');
  assert.deepEqual(body.iceServers, [{ urls: ['stun:stun.example.com:3478'] }]);

  const [headerPart, payloadPart, signaturePart] = body.token.split('.');
  assert.equal(body.token.split('.').length, 3);
  assert.deepEqual(decodeJwtPart(headerPart), { alg: 'HS256', typ: 'JWT' });
  const payload = decodeJwtPart(payloadPart);
  assert.equal(payload.iss, LIVEKIT_ENV.LIVEKIT_API_KEY);
  assert.equal(payload.sub, `viewer-${memberId}`);
  assert.equal(payload.nbf, Math.floor(new Date(T0).getTime() / 1000));
  assert.equal(payload.exp - payload.nbf, 600);
  assert.deepEqual(payload.video, {
    roomJoin: true,
    room: roomName,
    canPublish: false,
    canSubscribe: true,
    canPublishData: false,
  });
  const expectedSig = createHmac('sha256', LIVEKIT_ENV.LIVEKIT_API_SECRET)
    .update(`${headerPart}.${payloadPart}`)
    .digest('base64url');
  assert.equal(signaturePart, expectedSig);

  // Idempotent replay returns the same token with the replay header.
  const replay = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/viewer-token`, {
    token: memberToken,
    headers: { 'Idempotency-Key': key },
    env: LIVEKIT_ENV,
  });
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), body);

  // Reusing the key against another livestream path is an idempotency conflict.
  const secondStream = await seedLiveStream(db, {
    serverId, channelId, hostAccountId: memberId, state: 'live',
  });
  const crossPath = await makeRequest(app, 'POST', `/v1/livestreams/${secondStream}/viewer-token`, {
    token: memberToken,
    headers: { 'Idempotency-Key': key },
    env: LIVEKIT_ENV,
  });
  assert.equal(crossPath.status, 409);
  assert.equal((await readJson(crossPath)).error.code, 'idempotency_conflict');

  // Missing Idempotency-Key -> bad_request.
  const noKey = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/viewer-token`, {
    token: memberToken,
    env: LIVEKIT_ENV,
  });
  assert.equal(noKey.status, 400);
  assert.equal((await readJson(noKey)).error.code, 'bad_request');
});

test('viewer-token requires authentication, live state and LiveKit credentials', async () => {
  const world = await seedBasicWorld();
  const { app, db, clock, serverId, channelId, memberId, memberToken } = world;
  const live = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'live' });

  // Anonymous -> 401 (guest credential gap: valid Session required).
  const anon = await makeRequest(app, 'POST', `/v1/livestreams/${live}/viewer-token`, {
    headers: { 'Idempotency-Key': uuidv7() },
    env: LIVEKIT_ENV,
  });
  assert.equal(anon.status, 401);
  assert.equal((await readJson(anon)).error.code, 'unauthorized');

  // Non-live states and expired heartbeats are rejected with conflict.
  const approved = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'approved' });
  const ended = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'ended' });
  const expired = await seedLiveStream(db, {
    serverId, channelId, hostAccountId: memberId, state: 'live',
    heartbeatAt: '2026-12-25T07:00:00.000Z', expiresAt: '2026-12-25T07:05:00.000Z',
  });
  for (const streamId of [approved, ended, expired]) {
    const response = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/viewer-token`, {
      token: memberToken,
      headers: { 'Idempotency-Key': uuidv7() },
      env: LIVEKIT_ENV,
    });
    assert.equal(response.status, 409, `stream ${streamId} should conflict`);
    assert.equal((await readJson(response)).error.code, 'conflict');
  }

  // Nonexistent and non-public (hidden server) streams -> 404.
  const hiddenOwner = await seedAccount(db, { now: T0 });
  const hiddenServer = await seedServer(db, hiddenOwner, { name: 'Hidden', discoveryVisible: 0 });
  const hiddenChannel = await seedChannel(db, hiddenServer);
  const hiddenLive = await seedLiveStream(db, {
    serverId: hiddenServer, channelId: hiddenChannel, hostAccountId: hiddenOwner, state: 'live',
  });
  for (const streamId of [uuidv7(), hiddenLive]) {
    const response = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/viewer-token`, {
      token: memberToken,
      headers: { 'Idempotency-Key': uuidv7() },
      env: LIVEKIT_ENV,
    });
    assert.equal(response.status, 404);
    assert.equal((await readJson(response)).error.code, 'not_found');
  }

  const invalid = await makeRequest(app, 'POST', '/v1/livestreams/not-uuid/viewer-token', {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    env: LIVEKIT_ENV,
  });
  assert.equal(invalid.status, 400);
  assert.equal((await readJson(invalid)).error.details.field, 'path.livestreamId');

  // Missing LiveKit credentials -> 503 service_unavailable (fresh keys so nothing is cached).
  const noEnv = await makeRequest(app, 'POST', `/v1/livestreams/${live}/viewer-token`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(noEnv.status, 503);
  assert.equal((await readJson(noEnv)).error.code, 'service_unavailable');

  const partialEnv = await makeRequest(app, 'POST', `/v1/livestreams/${live}/viewer-token`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    env: { LIVEKIT_API_KEY: LIVEKIT_ENV.LIVEKIT_API_KEY },
  });
  assert.equal(partialEnv.status, 503);

  // Server without a LiveKit endpoint -> conflict.
  const noLkOwner = await seedAccount(db, { now: T0 });
  const noLkServer = await seedServer(db, noLkOwner, { name: 'No LK', livekitUrl: null });
  const noLkChannel = await seedChannel(db, noLkServer);
  const noLkLive = await seedLiveStream(db, {
    serverId: noLkServer, channelId: noLkChannel, hostAccountId: noLkOwner, state: 'live',
  });
  const noEndpoint = await makeRequest(app, 'POST', `/v1/livestreams/${noLkLive}/viewer-token`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    env: LIVEKIT_ENV,
  });
  assert.equal(noEndpoint.status, 409);
  assert.equal((await readJson(noEndpoint)).error.code, 'conflict');
  void clock;
});

// ---------------------------------------------------------------------------
// Reports
// ---------------------------------------------------------------------------

test('authenticated users can report a public livestream once and idempotent replays return the same report', async () => {
  const world = await seedBasicWorld();
  const { app, db, serverId, channelId, memberId, memberToken, outsiderId, outsiderToken } = world;
  const streamId = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'live' });
  const key = uuidv7();

  const response = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/reports`, {
    token: outsiderToken,
    headers: { 'Idempotency-Key': key },
    body: { reason: 'offensive content' },
  });
  assert.equal(response.status, 201);
  const body = await readJson(response);
  assertFields(body, REPORT_KEYS);
  assert.equal(body.livestreamId, streamId);
  assert.equal(body.reporterId, outsiderId);
  assert.equal(body.reason, 'offensive content');
  assert.equal(body.status, 'pending');
  assert.equal(body.createdAt, T0);

  const row = await db.prepare('SELECT * FROM livestream_reports WHERE id = ?').bind(body.reportId).first();
  assert.equal(row.server_id, serverId);
  assert.equal(row.livestream_id, streamId);
  assert.equal(row.reporter_account_id, outsiderId);
  assert.equal(row.reason, 'offensive content');
  assert.equal(row.status, 'pending');

  const audit = await db
    .prepare('SELECT action, target_type, target_id, server_id FROM audit_logs WHERE target_id = ?')
    .bind(body.reportId)
    .first();
  assert.equal(audit.action, 'livestream_report.create');
  assert.equal(audit.target_type, 'livestream_report');
  assert.equal(audit.server_id, serverId);

  // Idempotent replay.
  const replay = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/reports`, {
    token: outsiderToken,
    headers: { 'Idempotency-Key': key },
    body: { reason: 'offensive content' },
  });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), body);

  const count = await db.prepare('SELECT COUNT(*) AS n FROM livestream_reports').first();
  assert.equal(count.n, 1);
  const auditCount = await db
    .prepare('SELECT COUNT(*) AS n FROM audit_logs WHERE target_type = ?')
    .bind('livestream_report')
    .first();
  assert.equal(auditCount.n, 1);

  // Same user, new key, same livestream -> conflict (UNIQUE server/livestream/reporter).
  const duplicate = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/reports`, {
    token: outsiderToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { reason: 'again' },
  });
  assert.equal(duplicate.status, 409);
  assert.equal((await readJson(duplicate)).error.code, 'conflict');

  // Same key with a different payload -> idempotency conflict.
  const keyConflict = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/reports`, {
    token: outsiderToken,
    headers: { 'Idempotency-Key': key },
    body: { reason: 'different reason' },
  });
  assert.equal(keyConflict.status, 409);
  assert.equal((await readJson(keyConflict)).error.code, 'idempotency_conflict');

  // A different user can report the same livestream.
  const other = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/reports`, {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { reason: 'spam' },
  });
  assert.equal(other.status, 201);
  assert.equal((await readJson(other)).reporterId, memberId);
});

test('reports validate visibility, input and authentication', async () => {
  const world = await seedBasicWorld();
  const { app, db, serverId, channelId, memberId, memberToken } = world;
  const live = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'live' });

  // Public visibility required: missing, approved, ended, expired, hidden server -> 404.
  const approved = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'approved' });
  const ended = await seedLiveStream(db, { serverId, channelId, hostAccountId: memberId, state: 'ended' });
  const expired = await seedLiveStream(db, {
    serverId, channelId, hostAccountId: memberId, state: 'live',
    heartbeatAt: '2026-12-25T07:00:00.000Z', expiresAt: '2026-12-25T07:05:00.000Z',
  });
  const hiddenOwner = await seedAccount(db, { now: T0 });
  const hiddenServer = await seedServer(db, hiddenOwner, { name: 'Hidden', discoveryVisible: 0 });
  const hiddenChannel = await seedChannel(db, hiddenServer);
  const hiddenLive = await seedLiveStream(db, {
    serverId: hiddenServer, channelId: hiddenChannel, hostAccountId: hiddenOwner, state: 'live',
  });
  for (const streamId of [uuidv7(), approved, ended, expired, hiddenLive]) {
    const response = await makeRequest(app, 'POST', `/v1/livestreams/${streamId}/reports`, {
      token: memberToken,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { reason: 'bad' },
    });
    assert.equal(response.status, 404);
    assert.equal((await readJson(response)).error.code, 'not_found');
  }

  // Anonymous -> 401.
  const anon = await makeRequest(app, 'POST', `/v1/livestreams/${live}/reports`, {
    headers: { 'Idempotency-Key': uuidv7() },
    body: { reason: 'bad' },
  });
  assert.equal(anon.status, 401);

  // Input validation.
  for (const body of [
    {},
    { reason: '' },
    { reason: 'r'.repeat(281) },
    { reason: 42 },
    { reason: 'ok', extra: true },
  ]) {
    const response = await makeRequest(app, 'POST', `/v1/livestreams/${live}/reports`, {
      token: memberToken,
      headers: { 'Idempotency-Key': uuidv7() },
      body,
    });
    assert.equal(response.status, 400);
    assert.equal((await readJson(response)).error.code, 'validation_error');
  }

  const invalidId = await makeRequest(app, 'POST', '/v1/livestreams/bad-id/reports', {
    token: memberToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { reason: 'bad' },
  });
  assert.equal(invalidId.status, 400);
  assert.equal((await readJson(invalidId)).error.details.field, 'path.livestreamId');

  const noKey = await makeRequest(app, 'POST', `/v1/livestreams/${live}/reports`, {
    token: memberToken,
    body: { reason: 'bad' },
  });
  assert.equal(noKey.status, 400);
  assert.equal((await readJson(noKey)).error.code, 'bad_request');

  // Nothing was persisted by the failed attempts.
  const count = await db.prepare('SELECT COUNT(*) AS n FROM livestream_reports').first();
  assert.equal(count.n, 0);
});
