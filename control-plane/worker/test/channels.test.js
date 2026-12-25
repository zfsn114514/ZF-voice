// Channel domain route tests (src/routes/channels.js).
// Exercises the real D1 schema via test/helpers/memory-d1.js.

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import { registerChannelRoutes } from '../src/routes/channels.js';
import { uuidv7, randomToken } from '../src/auth/tokens.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';

const CHANNEL_KEYS = [
  'channelId', 'serverId', 'name', 'topic', 'visibility', 'passwordRequired',
  'whitelistEnabled', 'maxMembers', 'createdBy', 'createdAt', 'updatedAt',
].sort();
const JOIN_KEYS = ['channelId', 'serverId', 'roomName', 'joinedAt', 'canPublish', 'canSubscribe'].sort();
const MEMBER_KEYS = ['serverId', 'userId', 'role', 'nickname', 'joinedAt', 'mutedUntil', 'bannedUntil'].sort();
const WHITELIST_KEYS = ['channelId', 'userIds'].sort();
const PAGE_KEYS = ['items', 'nextCursor', 'hasMore'].sort();

function assertKeysExactly(object, expectedKeys) {
  assert.deepEqual(Object.keys(object).sort(), expectedKeys);
}

function createTestApp(db, clock = createClock(T0)) {
  return createApp({
    db,
    now: clock.now,
    registerRoutes: (router, deps) => registerChannelRoutes(router, deps),
  });
}

async function seedServer(db, ownerAccountId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  const now = overrides.now ?? T0;
  await db
    .prepare(
      `INSERT INTO servers
         (id, owner_account_id, name, secret_hash, status, max_channels, livekit_url, ice_servers_json, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'active', ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      ownerAccountId,
      overrides.name ?? 'Test Server',
      'a'.repeat(64),
      overrides.maxChannels ?? 50,
      overrides.livekitUrl ?? 'wss://voice.example.test',
      overrides.iceServersJson ?? '[]',
      now,
      now,
    )
    .run();
  await db
    .prepare(
      `INSERT INTO server_memberships (id, server_id, account_id, role, status, created_at, updated_at)
       VALUES (?, ?, ?, 'owner', 'active', ?, ?)`,
    )
    .bind(uuidv7(), id, ownerAccountId, now, now)
    .run();
  return id;
}

async function addServerMember(db, serverId, accountId, options = {}) {
  await db
    .prepare(
      `INSERT INTO server_memberships
         (id, server_id, account_id, role, status, nickname, muted_until_at, banned_until_at, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      uuidv7(),
      serverId,
      accountId,
      options.role ?? 'member',
      options.status ?? 'active',
      options.nickname ?? null,
      options.mutedUntil ?? null,
      options.bannedUntil ?? null,
      options.now ?? T0,
      options.now ?? T0,
    )
    .run();
}

async function seedChannel(db, serverId, createdBy, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  await db
    .prepare(
      `INSERT INTO channels
         (id, server_id, name, description, visibility, password_hash, whitelist_enabled,
          max_members, status, created_by_account_id, created_at, updated_at, deleted_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      serverId,
      overrides.name ?? `ch-${id.slice(-6)}`,
      overrides.topic ?? '',
      overrides.visibility ?? 'public',
      overrides.passwordHash ?? null,
      overrides.whitelistEnabled ? 1 : 0,
      overrides.maxMembers === undefined ? 100 : overrides.maxMembers,
      overrides.status ?? 'active',
      createdBy,
      overrides.createdAt ?? T0,
      overrides.updatedAt ?? T0,
      overrides.deletedAt ?? null,
    )
    .run();
  return id;
}

async function seedChannelMember(db, serverId, channelId, accountId, options = {}) {
  await db
    .prepare(
      `INSERT INTO channel_members (server_id, channel_id, account_id, joined_at, muted_until_at)
       VALUES (?, ?, ?, ?, ?)`,
    )
    .bind(serverId, channelId, accountId, options.joinedAt ?? T0, options.mutedUntil ?? null)
    .run();
}

async function seedAccountWithSession(db, clock, overrides = {}) {
  const accountId = await seedAccount(db, { now: T0, ...overrides });
  const session = await seedSession(db, accountId, { now: T0 });
  return { accountId, token: session.token };
}

async function expectError(response, status, code) {
  assert.equal(response.status, status);
  const body = await readJson(response);
  assert.equal(body.error.code, code);
  assert.equal(typeof body.error.message, 'string');
  assert.ok(body.error.requestId);
  return body;
}

function postChannel(app, token, serverId, body, key = uuidv7()) {
  return makeRequest(app, 'POST', `/v1/servers/${serverId}/channels`, {
    token,
    body,
    headers: key === null ? {} : { 'Idempotency-Key': key },
  });
}

function joinChannel(app, token, channelId, body, key = uuidv7()) {
  return makeRequest(app, 'POST', `/v1/channels/${channelId}/join`, {
    token,
    body,
    headers: key === null ? {} : { 'Idempotency-Key': key },
  });
}

async function createChannelViaApi(app, token, serverId, body) {
  const response = await postChannel(app, token, serverId, body);
  assert.equal(response.status, 201, `create channel failed: ${JSON.stringify(await readJson(response.clone()))}`);
  return readJson(response);
}

// ---------------------------------------------------------------------------
// Listing & visibility
// ---------------------------------------------------------------------------

test('channel list filters private channels for anonymous and non-members; paginates with scoped cursors', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const member = await seedAccountWithSession(db, clock);
  const outsider = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, member.accountId, { role: 'member' });

  const publicOld = await seedChannel(db, serverId, owner.accountId, {
    name: 'public-old',
    topic: 'Old public',
    visibility: 'public',
    createdAt: '2026-12-25T07:00:00.000Z',
  });
  const privateCh = await seedChannel(db, serverId, owner.accountId, {
    name: 'private-mid',
    visibility: 'private',
    passwordHash: 'pbkdf2-sha256$100000$c2FsdA$aGFzaA',
    createdAt: '2026-12-25T07:03:00.000Z',
  });
  const publicNew = await seedChannel(db, serverId, owner.accountId, {
    name: 'public-new',
    visibility: 'public',
    createdAt: '2026-12-25T07:05:00.000Z',
  });
  // Archived channels never appear in the directory.
  await seedChannel(db, serverId, owner.accountId, {
    name: 'archived-room',
    status: 'archived',
    createdAt: '2026-12-25T07:09:00.000Z',
  });

  // Anonymous sees only public active channels, newest first.
  const anon = await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels`);
  assert.equal(anon.status, 200);
  assert.equal(anon.headers.get('X-Protocol-Version'), '1');
  assert.ok(anon.headers.get('X-Request-Id'));
  assert.ok(anon.headers.get('X-RateLimit-Limit'));
  const anonBody = await readJson(anon);
  assertKeysExactly(anonBody, PAGE_KEYS);
  assert.deepEqual(anonBody.items.map((c) => c.channelId), [publicNew, publicOld]);
  assert.equal(anonBody.hasMore, false);
  assert.equal(anonBody.nextCursor, null);
  for (const item of anonBody.items) assertKeysExactly(item, CHANNEL_KEYS);

  // Server members see private channels too; the private channel's password hash is never exposed.
  const memberList = await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels`, { token: member.token });
  assert.equal(memberList.status, 200);
  const memberBody = await readJson(memberList);
  assert.deepEqual(memberBody.items.map((c) => c.channelId), [publicNew, privateCh, publicOld]);
  const privateItem = memberBody.items.find((c) => c.channelId === privateCh);
  assert.equal(privateItem.passwordRequired, true);
  assert.equal(JSON.stringify(privateItem).includes('password_hash'), false);

  // Authenticated outsiders do not see private channels.
  const outsiderList = await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels`, { token: outsider.token });
  assert.equal(outsiderList.status, 200);
  assert.deepEqual((await readJson(outsiderList)).items.map((c) => c.channelId), [publicNew, publicOld]);

  // Invalid token -> 401 (resolveSession required:false still validates presented tokens).
  const badToken = await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels`, { token: randomToken() });
  await expectError(badToken, 401, 'unauthorized');

  // Pagination: limit=1 then follow nextCursor; cursor is bound to caller scope.
  const page1Res = await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels?limit=1`);
  assert.equal(page1Res.status, 200);
  const page1 = await readJson(page1Res);
  assert.deepEqual(page1.items.map((c) => c.channelId), [publicNew]);
  assert.equal(page1.hasMore, true);
  assert.equal(typeof page1.nextCursor, 'string');

  const page2Res = await makeRequest(
    app,
    'GET',
    `/v1/servers/${serverId}/channels?limit=1&cursor=${encodeURIComponent(page1.nextCursor)}`,
  );
  assert.equal(page2Res.status, 200);
  const page2 = await readJson(page2Res);
  assert.deepEqual(page2.items.map((c) => c.channelId), [publicOld]);
  assert.equal(page2.hasMore, false);
  assert.equal(page2.nextCursor, null);

  // Cross-principal cursor reuse -> bad_request.
  const crossCursor = await makeRequest(
    app,
    'GET',
    `/v1/servers/${serverId}/channels?limit=1&cursor=${encodeURIComponent(page1.nextCursor)}`,
    { token: member.token },
  );
  await expectError(crossCursor, 400, 'bad_request');

  // Invalid pagination inputs.
  await expectError(await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels?limit=101`), 400, 'validation_error');
  await expectError(await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels?limit=0`), 400, 'validation_error');
  await expectError(await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels?cursor=abcd`), 400, 'bad_request');

  // Unknown / malformed serverId.
  await expectError(await makeRequest(app, 'GET', `/v1/servers/${uuidv7()}/channels`), 404, 'not_found');
  await expectError(await makeRequest(app, 'GET', '/v1/servers/not-a-uuid/channels'), 400, 'validation_error');

  // Suspended server -> forbidden.
  await db.prepare("UPDATE servers SET status = 'suspended' WHERE id = ?").bind(serverId).run();
  await expectError(await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels`), 403, 'forbidden');
});

// ---------------------------------------------------------------------------
// Create
// ---------------------------------------------------------------------------

test('create channel enforces owner-or-admin permissions and stores hashed password + mapped fields', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const admin = await seedAccountWithSession(db, clock);
  const member = await seedAccountWithSession(db, clock);
  const outsider = await seedAccountWithSession(db, clock);
  const ownerB = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, admin.accountId, { role: 'admin' });
  await addServerMember(db, serverId, member.accountId, { role: 'member' });
  const serverB = await seedServer(db, ownerB.accountId, { name: 'Other Server' });
  await addServerMember(db, serverB, admin.accountId, { role: 'admin' }); // admin elsewhere, non-member here

  // Anonymous / non-member / plain member rejected.
  await expectError(await postChannel(app, undefined, serverId, { name: 'nope' }), 401, 'unauthorized');
  await expectError(await postChannel(app, outsider.token, serverId, { name: 'nope' }), 403, 'forbidden');
  await expectError(await postChannel(app, member.token, serverId, { name: 'nope' }), 403, 'forbidden');
  await expectError(await postChannel(app, ownerB.token, serverId, { name: 'nope' }), 403, 'forbidden');

  // Missing / malformed Idempotency-Key.
  const noKey = await postChannel(app, owner.token, serverId, { name: 'nope' }, null);
  const noKeyBody = await expectError(noKey, 400, 'bad_request');
  assert.equal(noKeyBody.error.details.field, 'header.Idempotency-Key');
  await expectError(await postChannel(app, owner.token, serverId, { name: 'nope' }, 'not-a-uuid'), 400, 'bad_request');

  // Invalid serverId path.
  await expectError(await postChannel(app, owner.token, 'bad-id', { name: 'nope' }), 400, 'validation_error');
  await expectError(await postChannel(app, owner.token, uuidv7(), { name: 'nope' }), 404, 'not_found');

  // Admin can create.
  const adminRes = await postChannel(app, admin.token, serverId, { name: 'admin-room' });
  assert.equal(adminRes.status, 201);
  const adminChannel = await readJson(adminRes);
  assertKeysExactly(adminChannel, CHANNEL_KEYS);
  assert.equal(adminChannel.name, 'admin-room');
  assert.equal(adminChannel.visibility, 'public');
  assert.equal(adminChannel.passwordRequired, false);
  assert.equal(adminChannel.whitelistEnabled, false);
  assert.equal(adminChannel.maxMembers, 100);
  assert.equal(adminChannel.topic, '');

  // Owner creates a full channel; topic <-> description mapping, password hashed.
  const createRes = await postChannel(app, owner.token, serverId, {
    name: 'general',
    topic: 'Voice and chat',
    visibility: 'private',
    password: 'supersecret1',
    whitelistEnabled: true,
    maxMembers: 50,
  });
  assert.equal(createRes.status, 201);
  const channel = await readJson(createRes);
  assertKeysExactly(channel, CHANNEL_KEYS);
  assert.equal(channel.serverId, serverId);
  assert.equal(channel.name, 'general');
  assert.equal(channel.topic, 'Voice and chat');
  assert.equal(channel.visibility, 'private');
  assert.equal(channel.passwordRequired, true);
  assert.equal(channel.whitelistEnabled, true);
  assert.equal(channel.maxMembers, 50);
  assert.equal(channel.createdBy, owner.accountId);
  assert.equal(channel.createdAt, T0);
  assert.equal(channel.updatedAt, T0);
  assert.equal(JSON.stringify(channel).includes('supersecret1'), false);
  assert.equal('password' in channel, false);
  assert.equal('passwordHash' in channel, false);

  const row = await db
    .prepare('SELECT * FROM channels WHERE id = ?')
    .bind(channel.channelId)
    .first();
  assert.equal(row.description, 'Voice and chat');
  assert.equal(row.visibility, 'private');
  assert.equal(row.whitelist_enabled, 1);
  assert.equal(row.max_members, 50);
  assert.equal(row.status, 'active');
  assert.equal(row.created_by_account_id, owner.accountId);
  assert.match(row.password_hash, /^pbkdf2-sha256\$100000\$[A-Za-z0-9_-]+\$[A-Za-z0-9_-]+$/);
  assert.equal(row.password_hash.split('$').length, 4);
  assert.ok(row.password_hash.length <= 255);
  assert.equal(row.password_hash.includes('supersecret1'), false);

  // Two channels with the same password must not share a salt/hash.
  const second = await createChannelViaApi(app, owner.token, serverId, {
    name: 'general-2',
    password: 'supersecret1',
  });
  const row2 = await db.prepare('SELECT password_hash FROM channels WHERE id = ?').bind(second.channelId).first();
  assert.notEqual(row2.password_hash, row.password_hash);
});

test('create channel validates payload, enforces duplicate-name conflict, quota and idempotency', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId, { maxChannels: 2 });

  // Validation errors.
  const cases = [
    [{}, 'body.name', 'validation_error'],
    [{ name: '' }, 'body.name', 'validation_error'],
    [{ name: 'x'.repeat(65) }, 'body.name', 'validation_error'],
    [{ name: 123 }, 'body.name', 'validation_error'],
    [{ name: 'ok', visibility: 'secret' }, 'body.visibility', 'validation_error'],
    [{ name: 'ok', maxMembers: 0 }, 'body.maxMembers', 'validation_error'],
    [{ name: 'ok', maxMembers: 1.5 }, 'body.maxMembers', 'validation_error'],
    [{ name: 'ok', maxMembers: 100001 }, 'body.maxMembers', 'validation_error'],
    [{ name: 'ok', maxMembers: '5' }, 'body.maxMembers', 'validation_error'],
    [{ name: 'ok', password: 'short' }, 'body.password', 'validation_error'],
    [{ name: 'ok', password: 12345678 }, 'body.password', 'validation_error'],
    [{ name: 'ok', topic: 'x'.repeat(281) }, 'body.topic', 'validation_error'],
    [{ name: 'ok', whitelistEnabled: 'yes' }, 'body.whitelistEnabled', 'validation_error'],
    [{ name: 'ok', password: 'x'.repeat(129) }, 'body.password', 'validation_error'],
    [{ name: 'ok', extra: true }, 'body.extra', 'validation_error'],
  ];
  for (const [body, field, code] of cases) {
    const res = await postChannel(app, owner.token, serverId, body);
    const error = await expectError(res, 400, code);
    assert.equal(error.error.details.field, field, JSON.stringify(body));
  }
  // Invalid JSON -> bad_request.
  const badJson = await makeRequest(app, 'POST', `/v1/servers/${serverId}/channels`, {
    token: owner.token,
    rawBody: '{"name":',
    headers: { 'Content-Type': 'application/json', 'Idempotency-Key': uuidv7() },
  });
  await expectError(badJson, 400, 'bad_request');

  // Idempotent create + replay.
  const key = uuidv7();
  const body = { name: 'general', topic: 'Main', visibility: 'public', maxMembers: 20 };
  const first = await postChannel(app, owner.token, serverId, body, key);
  assert.equal(first.status, 201);
  const created = await readJson(first);
  assert.equal(first.headers.get('Idempotency-Replayed'), null);

  const replay = await postChannel(app, owner.token, serverId, body, key);
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), created);
  const count = await db.prepare('SELECT COUNT(*) AS c FROM channels WHERE server_id = ?').bind(serverId).first();
  assert.equal(Number(count.c), 1);

  // Same key with a different payload -> idempotency_conflict.
  await expectError(
    await postChannel(app, owner.token, serverId, { ...body, name: 'other' }, key),
    409,
    'idempotency_conflict',
  );

  // Duplicate name (case-insensitive) -> conflict.
  await expectError(await postChannel(app, owner.token, serverId, { name: 'general' }), 409, 'conflict');
  await expectError(await postChannel(app, owner.token, serverId, { name: 'GENERAL' }), 409, 'conflict');

  // maxMembers null -> stored as NULL (unlimited); omitted -> default 100.
  const nullCap = await createChannelViaApi(app, owner.token, serverId, { name: 'null-cap', maxMembers: null });
  assert.equal(nullCap.maxMembers, null);
  const nullRow = await db.prepare('SELECT max_members FROM channels WHERE id = ?').bind(nullCap.channelId).first();
  assert.equal(nullRow.max_members, null);

  // Quota: maxChannels = 2 (already 2 active channels: general, null-cap).
  await expectError(await postChannel(app, owner.token, serverId, { name: 'third' }), 413, 'quota_exceeded');
  // Count only non-deleted channels: soft-deleting one frees a slot.
  await db
    .prepare("UPDATE channels SET status = 'deleted', deleted_at = ?, updated_at = ? WHERE id = ?")
    .bind(T0, T0, created.channelId)
    .run();
  const third = await createChannelViaApi(app, owner.token, serverId, { name: 'third' });
  assert.equal(third.name, 'third');
  assert.equal(third.maxMembers, 100);
});

// ---------------------------------------------------------------------------
// Get / patch / delete
// ---------------------------------------------------------------------------

test('get channel enforces private visibility, hides deleted channels and validates inputs', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const member = await seedAccountWithSession(db, clock);
  const outsider = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, member.accountId, { role: 'member' });

  const publicId = await seedChannel(db, serverId, owner.accountId, {
    name: 'public',
    topic: 'Open to all',
    visibility: 'public',
  });
  const privateId = await seedChannel(db, serverId, owner.accountId, {
    name: 'private',
    visibility: 'private',
    passwordHash: 'pbkdf2-sha256$100000$c2FsdA$aGFzaA',
  });
  const deletedId = await seedChannel(db, serverId, owner.accountId, {
    name: 'deleted',
    status: 'deleted',
    deletedAt: T0,
  });

  const publicRes = await makeRequest(app, 'GET', `/v1/channels/${publicId}`);
  assert.equal(publicRes.status, 200);
  const publicBody = await readJson(publicRes);
  assertKeysExactly(publicBody, CHANNEL_KEYS);
  assert.equal(publicBody.topic, 'Open to all');
  assert.equal(publicBody.channelId, publicId);

  // Private channel: anonymous and non-members get 404; server members get 200.
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${privateId}`), 404, 'not_found');
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${privateId}`, { token: outsider.token }), 404, 'not_found');
  const memberPrivate = await makeRequest(app, 'GET', `/v1/channels/${privateId}`, { token: member.token });
  assert.equal(memberPrivate.status, 200);
  assert.equal((await readJson(memberPrivate)).passwordRequired, true);
  const ownerPrivate = await makeRequest(app, 'GET', `/v1/channels/${privateId}`, { token: owner.token });
  assert.equal(ownerPrivate.status, 200);

  // Deleted channel invisible to everyone.
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${deletedId}`), 404, 'not_found');
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${deletedId}`, { token: owner.token }), 404, 'not_found');

  // Unknown / invalid IDs and invalid bearer token.
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${uuidv7()}`), 404, 'not_found');
  await expectError(await makeRequest(app, 'GET', '/v1/channels/not-uuid'), 400, 'validation_error');
  await expectError(
    await makeRequest(app, 'GET', `/v1/channels/${publicId}`, { token: randomToken() }),
    401,
    'unauthorized',
  );
});

test('patch channel is owner/admin scoped to the channel server and updates mapped fields', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const admin = await seedAccountWithSession(db, clock);
  const member = await seedAccountWithSession(db, clock);
  const outsider = await seedAccountWithSession(db, clock);
  const ownerB = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, admin.accountId, { role: 'admin' });
  await addServerMember(db, serverId, member.accountId, { role: 'member' });
  const serverB = await seedServer(db, ownerB.accountId, { name: 'Server B' });
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'general', visibility: 'public' });
  const channelB = await seedChannel(db, serverB, ownerB.accountId, { name: 'other' });
  const deletedId = await seedChannel(db, serverId, owner.accountId, { name: 'gone', status: 'deleted', deletedAt: T0 });

  // Permission matrix.
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { body: { topic: 'x' } }),
    401,
    'unauthorized',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: member.token, body: { topic: 'x' } }),
    403,
    'forbidden',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: outsider.token, body: { topic: 'x' } }),
    403,
    'forbidden',
  );
  // Owner of another server cannot patch this server's channel.
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: ownerB.token, body: { topic: 'x' } }),
    403,
    'forbidden',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelB}`, { token: owner.token, body: { topic: 'x' } }),
    403,
    'forbidden',
  );

  // Owner updates every writable field.
  clock.advance(60);
  const updatedAt = '2026-12-25T08:01:00.000Z';
  const patchRes = await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, {
    token: owner.token,
    body: {
      name: 'renamed',
      topic: 'New topic',
      visibility: 'private',
      password: 'password123',
      whitelistEnabled: true,
      maxMembers: 25,
    },
  });
  assert.equal(patchRes.status, 200);
  const patched = await readJson(patchRes);
  assertKeysExactly(patched, CHANNEL_KEYS);
  assert.equal(patched.name, 'renamed');
  assert.equal(patched.topic, 'New topic');
  assert.equal(patched.visibility, 'private');
  assert.equal(patched.passwordRequired, true);
  assert.equal(patched.whitelistEnabled, true);
  assert.equal(patched.maxMembers, 25);
  assert.equal(patched.createdAt, T0);
  assert.equal(patched.updatedAt, updatedAt);
  const row = await db.prepare('SELECT * FROM channels WHERE id = ?').bind(channelId).first();
  assert.equal(row.description, 'New topic');
  assert.equal(row.name, 'renamed');
  assert.equal(row.visibility, 'private');
  assert.equal(row.whitelist_enabled, 1);
  assert.equal(row.max_members, 25);
  assert.equal(row.updated_at, updatedAt);
  assert.match(row.password_hash, /^pbkdf2-sha256\$100000\$/);
  assert.equal(JSON.stringify(patched).includes('password123'), false);

  // Clearing password and null maxMembers.
  const clearRes = await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, {
    token: admin.token,
    body: { password: null, maxMembers: null, visibility: 'public' },
  });
  assert.equal(clearRes.status, 200);
  const cleared = await readJson(clearRes);
  assert.equal(cleared.passwordRequired, false);
  assert.equal(cleared.maxMembers, null);
  assert.equal(cleared.visibility, 'public');
  const clearedRow = await db.prepare('SELECT password_hash, max_members FROM channels WHERE id = ?').bind(channelId).first();
  assert.equal(clearedRow.password_hash, null);
  assert.equal(clearedRow.max_members, null);

  // Empty patch is a no-op returning the current channel.
  const noop = await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: {} });
  assert.equal(noop.status, 200);
  assert.equal((await readJson(noop)).name, 'renamed');

  // Duplicate name (case-insensitive) -> 409 conflict.
  await seedChannel(db, serverId, owner.accountId, { name: 'beta' });
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: { name: 'beta' } }),
    409,
    'conflict',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: { name: 'BETA' } }),
    409,
    'conflict',
  );

  // Validation errors.
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: { name: '' } }),
    400,
    'validation_error',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: { visibility: 'nope' } }),
    400,
    'validation_error',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: { maxMembers: 0 } }),
    400,
    'validation_error',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: { password: 'short' } }),
    400,
    'validation_error',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: { bogus: 1 } }),
    400,
    'validation_error',
  );

  // Unknown / deleted channels -> 404.
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${uuidv7()}`, { token: owner.token, body: { topic: 'x' } }),
    404,
    'not_found',
  );
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${deletedId}`, { token: owner.token, body: { topic: 'x' } }),
    404,
    'not_found',
  );
  await expectError(
    await makeRequest(app, 'PATCH', '/v1/channels/nope', { token: owner.token, body: { topic: 'x' } }),
    400,
    'validation_error',
  );

  const audits = await db
    .prepare("SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'channel.update' AND result = 'success'")
    .first();
  assert.ok(Number(audits.c) >= 2);
});

test('delete channel soft-deletes, hides it everywhere and is owner/admin only', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const admin = await seedAccountWithSession(db, clock);
  const member = await seedAccountWithSession(db, clock);
  const outsider = await seedAccountWithSession(db, clock);
  const ownerB = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  const serverB = await seedServer(db, ownerB.accountId, { name: 'Server B' });
  await addServerMember(db, serverId, admin.accountId, { role: 'admin' });
  await addServerMember(db, serverId, member.accountId, { role: 'member' });
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'doomed' });
  const adminChannel = await seedChannel(db, serverId, owner.accountId, { name: 'admin-doomed' });
  const alreadyDeleted = await seedChannel(db, serverId, owner.accountId, {
    name: 'already-gone',
    status: 'deleted',
    deletedAt: T0,
  });

  // Permission matrix.
  await expectError(await makeRequest(app, 'DELETE', `/v1/channels/${channelId}`), 401, 'unauthorized');
  await expectError(await makeRequest(app, 'DELETE', `/v1/channels/${channelId}`, { token: member.token }), 403, 'forbidden');
  await expectError(await makeRequest(app, 'DELETE', `/v1/channels/${channelId}`, { token: outsider.token }), 403, 'forbidden');
  await expectError(await makeRequest(app, 'DELETE', `/v1/channels/${channelId}`, { token: ownerB.token }), 403, 'forbidden');

  // Owner deletes.
  clock.advance(30);
  const deletedAt = '2026-12-25T08:00:30.000Z';
  const deleteRes = await makeRequest(app, 'DELETE', `/v1/channels/${channelId}`, { token: owner.token });
  assert.equal(deleteRes.status, 204);
  assert.equal(await deleteRes.text(), '');
  const row = await db.prepare('SELECT status, deleted_at, updated_at, name FROM channels WHERE id = ?').bind(channelId).first();
  assert.equal(row.status, 'deleted');
  assert.equal(row.deleted_at, deletedAt);
  assert.equal(row.updated_at, deletedAt);
  assert.equal(row.name, 'doomed');

  // Invisible afterwards: get, list, patch, delete, join all fail.
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${channelId}`), 404, 'not_found');
  await expectError(
    await makeRequest(app, 'PATCH', `/v1/channels/${channelId}`, { token: owner.token, body: { topic: 'x' } }),
    404,
    'not_found',
  );
  await expectError(await makeRequest(app, 'DELETE', `/v1/channels/${channelId}`, { token: owner.token }), 404, 'not_found');
  await expectError(
    await joinChannel(app, owner.token, channelId, {}, uuidv7()),
    404,
    'not_found',
  );
  await expectError(await makeRequest(app, 'DELETE', `/v1/channels/${alreadyDeleted}`, { token: owner.token }), 404, 'not_found');
  const listRes = await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels`, { token: owner.token });
  const list = await readJson(listRes);
  assert.equal(list.items.some((c) => c.channelId === channelId), false);
  assert.equal(list.items.some((c) => c.channelId === adminChannel), true);

  // Admin may delete too.
  const adminDelete = await makeRequest(app, 'DELETE', `/v1/channels/${adminChannel}`, { token: admin.token });
  assert.equal(adminDelete.status, 204);

  const audit = await db
    .prepare("SELECT target_id, channel_id, result FROM audit_logs WHERE action = 'channel.delete' AND target_id = ?")
    .bind(channelId)
    .all();
  assert.equal(audit.results.length, 1);
  assert.equal(audit.results[0].target_id, channelId);
  assert.equal(audit.results[0].channel_id, channelId);
  assert.equal(audit.results[0].result, 'success');
  const adminAudit = await db
    .prepare("SELECT target_id, result FROM audit_logs WHERE action = 'channel.delete' AND target_id = ?")
    .bind(adminChannel)
    .all();
  assert.equal(adminAudit.results.length, 1);
  assert.equal(adminAudit.results[0].result, 'success');
});

// ---------------------------------------------------------------------------
// Join
// ---------------------------------------------------------------------------

test('join public channel succeeds, replays idempotently and re-join is idempotent', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const member1 = await seedAccountWithSession(db, clock);
  const member2 = await seedAccountWithSession(db, clock);
  const outsider = await seedAccountWithSession(db, clock);
  const ownerB = await seedAccountWithSession(db, clock);
  const ownerC = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, member1.accountId, { role: 'member' });
  await addServerMember(db, serverId, member2.accountId, { role: 'admin' });
  await seedServer(db, ownerB.accountId, { name: 'Server B' });
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'lobby', maxMembers: 10 });
  const suspendedServer = await seedServer(db, ownerC.accountId, { name: 'Suspended' });
  const suspendedChannel = await seedChannel(db, suspendedServer, ownerC.accountId, { name: 'frozen' });
  await db.prepare("UPDATE servers SET status = 'suspended' WHERE id = ?").bind(suspendedServer).run();

  // Guest gap: no credentials -> 401 (no guest credential issuance in v1).
  await expectError(await joinChannel(app, undefined, channelId, {}), 401, 'unauthorized');

  const key = uuidv7();
  const body = { channelPassword: null };
  const first = await joinChannel(app, member1.token, channelId, body, key);
  assert.equal(first.status, 200);
  const joined = await readJson(first);
  assertKeysExactly(joined, JOIN_KEYS);
  assert.equal(joined.channelId, channelId);
  assert.equal(joined.serverId, serverId);
  assert.equal(joined.roomName, `srv-${serverId}-chn-${channelId}`);
  assert.equal(joined.joinedAt, T0);
  assert.equal(joined.canPublish, true);
  assert.equal(joined.canSubscribe, true);
  const memberRow = await db
    .prepare('SELECT * FROM channel_members WHERE channel_id = ? AND account_id = ?')
    .bind(channelId, member1.accountId)
    .first();
  assert.equal(memberRow.joined_at, T0);
  assert.equal(memberRow.server_id, serverId);

  // Same Idempotency-Key + same body -> replay with the stored response.
  const replay = await joinChannel(app, member1.token, channelId, body, key);
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), joined);
  // Same key with a different payload -> idempotency_conflict.
  await expectError(
    await joinChannel(app, member1.token, channelId, { channelPassword: 'different' }, key),
    409,
    'idempotency_conflict',
  );

  // Re-join with a fresh key after time passes: idempotent, keeps original joinedAt.
  clock.advance(300);
  const rejoin = await joinChannel(app, member1.token, channelId, body, uuidv7());
  assert.equal(rejoin.status, 200);
  assert.equal(rejoin.headers.get('Idempotency-Replayed'), null);
  const rejoined = await readJson(rejoin);
  assert.equal(rejoined.joinedAt, T0);
  assert.equal(rejoined.canPublish, true);
  const count = await db
    .prepare('SELECT COUNT(*) AS c FROM channel_members WHERE channel_id = ? AND account_id = ?')
    .bind(channelId, member1.accountId)
    .first();
  assert.equal(Number(count.c), 1);
  clock.set(T0);

  // Admin joins too; canPublish true.
  const adminJoin = await joinChannel(app, member2.token, channelId, {}, uuidv7());
  assert.equal(adminJoin.status, 200);
  assert.equal((await readJson(adminJoin)).canPublish, true);

  // Non-member of the server -> 403 and a denied audit entry.
  await expectError(await joinChannel(app, outsider.token, channelId, {}, uuidv7()), 403, 'forbidden');
  const deniedAudit = await db
    .prepare("SELECT details_json FROM audit_logs WHERE action = 'channel.join' AND result = 'denied' AND actor_account_id = ?")
    .bind(outsider.accountId)
    .first();
  assert.ok(deniedAudit);
  assert.equal(JSON.parse(deniedAudit.details_json).reason, 'not_server_member');

  // Suspended server -> 403; unknown / invalid / deleted channel.
  await expectError(await joinChannel(app, ownerC.token, suspendedChannel, {}, uuidv7()), 403, 'forbidden');
  await expectError(await joinChannel(app, member1.token, uuidv7(), {}, uuidv7()), 404, 'not_found');
  await expectError(await joinChannel(app, member1.token, 'bad-id', {}, uuidv7()), 400, 'validation_error');
  await db
    .prepare("UPDATE channels SET status = 'deleted', deleted_at = ?, updated_at = ? WHERE id = ?")
    .bind(T0, T0, channelId)
    .run();
  await expectError(await joinChannel(app, member1.token, channelId, {}, uuidv7()), 404, 'not_found');

  // Request validation on a fresh channel.
  const channel2 = await seedChannel(db, serverId, owner.accountId, { name: 'lobby-2' });
  const missingKey = await joinChannel(app, member1.token, channel2, {}, null);
  const missingKeyBody = await expectError(missingKey, 400, 'bad_request');
  assert.equal(missingKeyBody.error.details.field, 'header.Idempotency-Key');
  await expectError(
    await joinChannel(app, member1.token, channel2, {}, 'not-uuid'),
    400,
    'bad_request',
  );
  await expectError(await joinChannel(app, member1.token, channel2, { extra: true }, uuidv7()), 400, 'validation_error');
  await expectError(
    await joinChannel(app, member1.token, channel2, { channelPassword: 123 }, uuidv7()),
    400,
    'validation_error',
  );
  const badJson = await makeRequest(app, 'POST', `/v1/channels/${channel2}/join`, {
    token: member1.token,
    rawBody: '{oops',
    headers: { 'Content-Type': 'application/json', 'Idempotency-Key': uuidv7() },
  });
  await expectError(badJson, 400, 'bad_request');

  const successAudits = await db
    .prepare("SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'channel.join' AND result = 'success'")
    .first();
  assert.ok(Number(successAudits.c) >= 2);
});

test('join private/password channels requires the correct password; private channels are hidden from listing', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const member1 = await seedAccountWithSession(db, clock);
  const member2 = await seedAccountWithSession(db, clock);
  const member3 = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, member1.accountId, { role: 'member' });
  await addServerMember(db, serverId, member2.accountId, { role: 'member' });
  await addServerMember(db, serverId, member3.accountId, { role: 'member' });

  const privateCh = await createChannelViaApi(app, owner.token, serverId, {
    name: 'secret-room',
    visibility: 'private',
    password: 'secret-pass-1',
  });
  const publicPasswordCh = await createChannelViaApi(app, owner.token, serverId, {
    name: 'locked-public',
    visibility: 'public',
    password: 'public-pass-1',
  });
  const privateOpen = await createChannelViaApi(app, owner.token, serverId, {
    name: 'private-no-password',
    visibility: 'private',
  });
  assert.equal(privateCh.passwordRequired, true);

  // Private channel: missing or wrong password -> 403.
  await expectError(await joinChannel(app, member1.token, privateCh.channelId, {}, uuidv7()), 403, 'forbidden');
  await expectError(
    await joinChannel(app, member1.token, privateCh.channelId, { channelPassword: null }, uuidv7()),
    403,
    'forbidden',
  );
  await expectError(
    await joinChannel(app, member1.token, privateCh.channelId, { channelPassword: 'wrong-password' }, uuidv7()),
    403,
    'forbidden',
  );
  assert.equal(
    await db.prepare('SELECT COUNT(*) AS c FROM channel_members WHERE channel_id = ?').bind(privateCh.channelId).first().then((r) => Number(r.c)),
    0,
  );
  // Correct password -> 200 and membership created.
  const okPrivate = await joinChannel(app, member1.token, privateCh.channelId, { channelPassword: 'secret-pass-1' }, uuidv7());
  assert.equal(okPrivate.status, 200);
  const okPrivateBody = await readJson(okPrivate);
  assert.equal(okPrivateBody.canPublish, true);
  assert.equal(JSON.stringify(okPrivateBody).includes('secret-pass-1'), false);

  // Public channel with a password has the same password gate.
  await expectError(await joinChannel(app, member2.token, publicPasswordCh.channelId, {}, uuidv7()), 403, 'forbidden');
  await expectError(
    await joinChannel(app, member2.token, publicPasswordCh.channelId, { channelPassword: 'nope-nope' }, uuidv7()),
    403,
    'forbidden',
  );
  const okPublicPw = await joinChannel(app, member2.token, publicPasswordCh.channelId, { channelPassword: 'public-pass-1' }, uuidv7());
  assert.equal(okPublicPw.status, 200);

  // Password-protected channel does not leak its password or hash in any response.
  const getRes = await makeRequest(app, 'GET', `/v1/channels/${privateCh.channelId}`, { token: owner.token });
  const getBody = await readJson(getRes);
  assert.equal(JSON.stringify(getBody).includes('secret-pass-1'), false);

  // Private channel without password is joinable by server members, but not listed publicly.
  const listAnon = await readJson(await makeRequest(app, 'GET', `/v1/servers/${serverId}/channels`));
  assert.equal(listAnon.items.some((c) => c.channelId === privateOpen.channelId), false);
  const okOpen = await joinChannel(app, member3.token, privateOpen.channelId, {}, uuidv7());
  assert.equal(okOpen.status, 200);

  const deniedReasons = await db
    .prepare("SELECT details_json FROM audit_logs WHERE action = 'channel.join' AND result = 'denied'")
    .all();
  const reasons = deniedReasons.results.map((r) => JSON.parse(r.details_json).reason);
  assert.ok(reasons.includes('password_required'));
  assert.ok(reasons.includes('invalid_password'));
});

test('join enforces whitelist, ban, mute and channel capacity', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const bannedStatus = await seedAccountWithSession(db, clock);
  const bannedFuture = await seedAccountWithSession(db, clock);
  const bannedPast = await seedAccountWithSession(db, clock);
  const mutedUser = await seedAccountWithSession(db, clock);
  const channelMuted = await seedAccountWithSession(db, clock);
  const capUser1 = await seedAccountWithSession(db, clock);
  const capUser2 = await seedAccountWithSession(db, clock);
  const capUser3 = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, bannedStatus.accountId, { status: 'banned' });
  await addServerMember(db, serverId, bannedFuture.accountId, { bannedUntil: '2027-01-01T00:00:00.000Z' });
  await addServerMember(db, serverId, bannedPast.accountId, { bannedUntil: '2026-01-01T00:00:00.000Z' });
  await addServerMember(db, serverId, mutedUser.accountId, { mutedUntil: '2027-01-01T00:00:00.000Z' });
  await addServerMember(db, serverId, channelMuted.accountId, { role: 'member' });
  await addServerMember(db, serverId, capUser1.accountId, { role: 'member' });
  await addServerMember(db, serverId, capUser2.accountId, { role: 'member' });
  await addServerMember(db, serverId, capUser3.accountId, { role: 'member' });

  const openCh = await seedChannel(db, serverId, owner.accountId, { name: 'open' });
  const whitelistCh = await seedChannel(db, serverId, owner.accountId, {
    name: 'vip',
    whitelistEnabled: true,
  });
  const capCh = await seedChannel(db, serverId, owner.accountId, { name: 'cap-1', maxMembers: 1 });
  const unlimitedCh = await seedChannel(db, serverId, owner.accountId, { name: 'unlimited', maxMembers: null });
  const archivedCh = await seedChannel(db, serverId, owner.accountId, { name: 'archived', status: 'archived' });
  await seedChannelMember(db, serverId, whitelistCh, owner.accountId, { joinedAt: T0 });

  // Banned membership status / active ban window -> 403.
  await expectError(await joinChannel(app, bannedStatus.token, openCh, {}, uuidv7()), 403, 'forbidden');
  await expectError(await joinChannel(app, bannedFuture.token, openCh, {}, uuidv7()), 403, 'forbidden');
  // Expired ban no longer blocks.
  const pastBanJoin = await joinChannel(app, bannedPast.token, openCh, {}, uuidv7());
  assert.equal(pastBanJoin.status, 200);
  assert.equal((await readJson(pastBanJoin)).canPublish, true);

  // Server-level mute: join allowed but canPublish=false, canSubscribe=true, audited.
  const mutedJoin = await joinChannel(app, mutedUser.token, openCh, {}, uuidv7());
  assert.equal(mutedJoin.status, 200);
  const mutedBody = await readJson(mutedJoin);
  assert.equal(mutedBody.canPublish, false);
  assert.equal(mutedBody.canSubscribe, true);

  // Channel-level mute also disables publishing.
  await seedChannelMember(db, serverId, openCh, channelMuted.accountId, {
    joinedAt: '2026-12-25T07:00:00.000Z',
    mutedUntil: '2027-06-01T00:00:00.000Z',
  });
  const channelMutedJoin = await joinChannel(app, channelMuted.token, openCh, {}, uuidv7());
  assert.equal(channelMutedJoin.status, 200);
  assert.equal((await readJson(channelMutedJoin)).canPublish, false);

  // Whitelist: non-whitelisted member rejected until added via PUT.
  await expectError(await joinChannel(app, mutedUser.token, whitelistCh, {}, uuidv7()), 403, 'forbidden');
  const putRes = await makeRequest(app, 'PUT', `/v1/channels/${whitelistCh}/whitelist`, {
    token: owner.token,
    body: { channelId: whitelistCh, userIds: [mutedUser.accountId] },
  });
  assert.equal(putRes.status, 200);
  const allowedJoin = await joinChannel(app, mutedUser.token, whitelistCh, {}, uuidv7());
  assert.equal(allowedJoin.status, 200);
  assert.equal((await readJson(allowedJoin)).canPublish, false);
  await expectError(await joinChannel(app, bannedStatus.token, whitelistCh, {}, uuidv7()), 403, 'forbidden');

  // Capacity: maxMembers=1 -> second member quota_exceeded (413); existing member re-joins fine.
  assert.equal((await joinChannel(app, capUser1.token, capCh, {}, uuidv7())).status, 200);
  const full = await joinChannel(app, capUser2.token, capCh, {}, uuidv7());
  const fullBody = await expectError(full, 413, 'quota_exceeded');
  assert.equal(fullBody.error.details.maxMembers, 1);
  const rejoinFull = await joinChannel(app, capUser1.token, capCh, {}, uuidv7());
  assert.equal(rejoinFull.status, 200);
  assert.equal(
    Number((await db.prepare('SELECT COUNT(*) AS c FROM channel_members WHERE channel_id = ?').bind(capCh).first()).c),
    1,
  );

  // maxMembers = NULL means unlimited.
  for (const user of [capUser1, capUser2, capUser3, mutedUser]) {
    const res = await joinChannel(app, user.token, unlimitedCh, {}, uuidv7());
    assert.equal(res.status, 200);
  }
  const unlimitedCount = await db
    .prepare('SELECT COUNT(*) AS c FROM channel_members WHERE channel_id = ?')
    .bind(unlimitedCh)
    .first();
  assert.ok(Number(unlimitedCount.c) >= 4);

  // Archived channel -> 403.
  await expectError(await joinChannel(app, capUser3.token, archivedCh, {}, uuidv7()), 403, 'forbidden');
});

// ---------------------------------------------------------------------------
// Channel members list
// ---------------------------------------------------------------------------

test('channel members list returns contract Member fields with visibility checks and pagination', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const admin = await seedAccountWithSession(db, clock);
  const member1 = await seedAccountWithSession(db, clock);
  const outsider = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, admin.accountId, {
    role: 'admin',
    bannedUntil: '2027-01-01T00:00:00.000Z',
  });
  await addServerMember(db, serverId, member1.accountId, {
    role: 'member',
    nickname: 'Mia',
    mutedUntil: '2027-02-01T00:00:00.000Z',
  });
  const publicCh = await seedChannel(db, serverId, owner.accountId, { name: 'public' });
  const privateCh = await seedChannel(db, serverId, owner.accountId, { name: 'private', visibility: 'private' });
  const deletedCh = await seedChannel(db, serverId, owner.accountId, { name: 'deleted', status: 'deleted', deletedAt: T0 });

  await seedChannelMember(db, serverId, publicCh, admin.accountId, { joinedAt: '2026-12-25T08:00:30.000Z' });
  await seedChannelMember(db, serverId, publicCh, member1.accountId, {
    joinedAt: '2026-12-25T08:01:00.000Z',
    mutedUntil: '2027-05-01T00:00:00.000Z',
  });
  await seedChannelMember(db, serverId, publicCh, owner.accountId, { joinedAt: '2026-12-25T08:01:30.000Z' });
  await seedChannelMember(db, serverId, privateCh, owner.accountId, { joinedAt: T0 });

  // Guests / anonymous have no credential -> 401.
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${publicCh}/members`), 401, 'unauthorized');

  // Public channel visible to any authenticated user.
  const outsiderRes = await makeRequest(app, 'GET', `/v1/channels/${publicCh}/members`, { token: outsider.token });
  assert.equal(outsiderRes.status, 200);
  const all = await readJson(outsiderRes);
  assertKeysExactly(all, PAGE_KEYS);
  assert.deepEqual(
    all.items.map((m) => m.userId),
    [admin.accountId, member1.accountId, owner.accountId],
  );
  assert.equal(all.hasMore, false);
  assert.equal(all.nextCursor, null);
  for (const item of all.items) assertKeysExactly(item, MEMBER_KEYS);
  assert.deepEqual(all.items[0], {
    serverId,
    userId: admin.accountId,
    role: 'admin',
    nickname: null,
    joinedAt: '2026-12-25T08:00:30.000Z',
    mutedUntil: null,
    bannedUntil: '2027-01-01T00:00:00.000Z',
  });
  assert.deepEqual(all.items[1], {
    serverId,
    userId: member1.accountId,
    role: 'member',
    nickname: 'Mia',
    joinedAt: '2026-12-25T08:01:00.000Z',
    mutedUntil: '2027-05-01T00:00:00.000Z', // latest of channel/server mute
    bannedUntil: null,
  });
  assert.equal(all.items[2].role, 'owner');
  assert.equal(all.items[2].nickname, null);

  // Pagination.
  const page1Res = await makeRequest(app, 'GET', `/v1/channels/${publicCh}/members?limit=2`, { token: member1.token });
  const page1 = await readJson(page1Res);
  assert.deepEqual(page1.items.map((m) => m.userId), [admin.accountId, member1.accountId]);
  assert.equal(page1.hasMore, true);
  assert.equal(typeof page1.nextCursor, 'string');

  const page2 = await readJson(
    await makeRequest(
      app,
      'GET',
      `/v1/channels/${publicCh}/members?limit=2&cursor=${encodeURIComponent(page1.nextCursor)}`,
      { token: member1.token },
    ),
  );
  assert.deepEqual(page2.items.map((m) => m.userId), [owner.accountId]);
  assert.equal(page2.hasMore, false);
  assert.equal(page2.nextCursor, null);

  // Cursor is bound to the requesting principal.
  await expectError(
    await makeRequest(
      app,
      'GET',
      `/v1/channels/${publicCh}/members?limit=2&cursor=${encodeURIComponent(page1.nextCursor)}`,
      { token: outsider.token },
    ),
    400,
    'bad_request',
  );

  // Private channel: non-member server outsider gets 403; server members get 200.
  await expectError(
    await makeRequest(app, 'GET', `/v1/channels/${privateCh}/members`, { token: outsider.token }),
    403,
    'forbidden',
  );
  const privateMembers = await makeRequest(app, 'GET', `/v1/channels/${privateCh}/members`, { token: member1.token });
  assert.equal(privateMembers.status, 200);
  assert.deepEqual((await readJson(privateMembers)).items.map((m) => m.userId), [owner.accountId]);

  // Unknown / deleted / invalid channel.
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${uuidv7()}/members`, { token: member1.token }), 404, 'not_found');
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${deletedCh}/members`, { token: owner.token }), 404, 'not_found');
  await expectError(await makeRequest(app, 'GET', '/v1/channels/bad/members', { token: owner.token }), 400, 'validation_error');
  await expectError(
    await makeRequest(app, 'GET', `/v1/channels/${publicCh}/members?limit=999`, { token: owner.token }),
    400,
    'validation_error',
  );
});

// ---------------------------------------------------------------------------
// Whitelist
// ---------------------------------------------------------------------------

test('whitelist read/replace is owner-or-admin only, rejects cross-server users and replaces atomically', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, clock);
  const admin = await seedAccountWithSession(db, clock);
  const member1 = await seedAccountWithSession(db, clock);
  const member2 = await seedAccountWithSession(db, clock);
  const outsider = await seedAccountWithSession(db, clock);
  const ownerB = await seedAccountWithSession(db, clock);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, admin.accountId, { role: 'admin' });
  await addServerMember(db, serverId, member1.accountId, { role: 'member' });
  await addServerMember(db, serverId, member2.accountId, { role: 'member' });
  const serverB = await seedServer(db, ownerB.accountId, { name: 'Server B' });
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'vip', whitelistEnabled: true });
  const deletedId = await seedChannel(db, serverId, owner.accountId, { name: 'deleted', status: 'deleted', deletedAt: T0 });

  const putWhitelist = (token, body, id = channelId) =>
    makeRequest(app, 'PUT', `/v1/channels/${id}/whitelist`, { token, body });

  // Permission matrix for GET.
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${channelId}/whitelist`), 401, 'unauthorized');
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${channelId}/whitelist`, { token: member1.token }), 403, 'forbidden');
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${channelId}/whitelist`, { token: outsider.token }), 403, 'forbidden');
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${channelId}/whitelist`, { token: ownerB.token }), 403, 'forbidden');

  const initial = await makeRequest(app, 'GET', `/v1/channels/${channelId}/whitelist`, { token: owner.token });
  assert.equal(initial.status, 200);
  const initialBody = await readJson(initial);
  assertKeysExactly(initialBody, WHITELIST_KEYS);
  assert.deepEqual(initialBody, { channelId, userIds: [] });

  // Owner writes a whitelist.
  const put1 = await putWhitelist(owner.token, { channelId, userIds: [member1.accountId, member2.accountId] });
  assert.equal(put1.status, 200);
  const put1Body = await readJson(put1);
  assertKeysExactly(put1Body, WHITELIST_KEYS);
  assert.equal(put1Body.channelId, channelId);
  assert.deepEqual([...put1Body.userIds].sort(), [member1.accountId, member2.accountId].sort());
  const get1 = await readJson(await makeRequest(app, 'GET', `/v1/channels/${channelId}/whitelist`, { token: admin.token }));
  assert.deepEqual([...get1.userIds].sort(), [member1.accountId, member2.accountId].sort());

  // Admin replaces atomically: previous members removed.
  const put2 = await putWhitelist(admin.token, { channelId, userIds: [member2.accountId] });
  assert.equal(put2.status, 200);
  assert.deepEqual(await readJson(put2), { channelId, userIds: [member2.accountId] });
  const get2 = await readJson(await makeRequest(app, 'GET', `/v1/channels/${channelId}/whitelist`, { token: owner.token }));
  assert.deepEqual(get2.userIds, [member2.accountId]);

  // Duplicates collapse to one row.
  const dupRes = await putWhitelist(owner.token, { channelId, userIds: [member1.accountId, member1.accountId] });
  assert.equal(dupRes.status, 200);
  assert.deepEqual((await readJson(dupRes)).userIds, [member1.accountId]);
  const rows = await db
    .prepare('SELECT account_id, server_id, added_by_account_id, created_at FROM channel_whitelist WHERE channel_id = ?')
    .bind(channelId)
    .all();
  assert.equal(rows.results.length, 1);
  assert.equal(rows.results[0].account_id, member1.accountId);
  assert.equal(rows.results[0].server_id, serverId);
  assert.equal(rows.results[0].added_by_account_id, owner.accountId);
  assert.equal(rows.results[0].created_at, T0);

  // Cross-server userId rejected (atomic: previous whitelist untouched).
  const crossServer = await putWhitelist(owner.token, { channelId, userIds: [member2.accountId, ownerB.accountId] });
  const crossBody = await expectError(crossServer, 400, 'validation_error');
  assert.equal(crossBody.error.details.field, 'body.userIds');
  const nonServerUser = await putWhitelist(owner.token, { channelId, userIds: [member2.accountId, outsider.accountId] });
  await expectError(nonServerUser, 400, 'validation_error');
  const afterFailed = await readJson(await makeRequest(app, 'GET', `/v1/channels/${channelId}/whitelist`, { token: owner.token }));
  assert.deepEqual(afterFailed.userIds, [member1.accountId]);

  // PUT permission matrix.
  await expectError(await putWhitelist(undefined, { channelId, userIds: [] }), 401, 'unauthorized');
  await expectError(await putWhitelist(member1.token, { channelId, userIds: [] }), 403, 'forbidden');
  await expectError(await putWhitelist(outsider.token, { channelId, userIds: [] }), 403, 'forbidden');
  await expectError(await putWhitelist(ownerB.token, { channelId, userIds: [] }), 403, 'forbidden');

  // Validation errors.
  await expectError(await putWhitelist(owner.token, { userIds: [] }), 400, 'validation_error');
  await expectError(await putWhitelist(owner.token, { channelId: uuidv7(), userIds: [] }), 400, 'validation_error');
  await expectError(await putWhitelist(owner.token, { channelId, userIds: 'nope' }), 400, 'validation_error');
  const badItem = await expectError(await putWhitelist(owner.token, { channelId, userIds: [member1.accountId, 'bad'] }), 400, 'validation_error');
  assert.equal(badItem.error.details.field, 'body.userIds[1]');
  await expectError(await putWhitelist(owner.token, { channelId, userIds: [], extra: true }), 400, 'validation_error');
  await expectError(await putWhitelist(owner.token, { channelId, userIds: [] }, 'bad-id'), 400, 'validation_error');
  await expectError(await putWhitelist(owner.token, { channelId, userIds: [] }, uuidv7()), 404, 'not_found');
  await expectError(await putWhitelist(owner.token, { channelId, userIds: [] }, deletedId), 404, 'not_found');
  await expectError(await makeRequest(app, 'GET', `/v1/channels/${deletedId}/whitelist`, { token: owner.token }), 404, 'not_found');

  const invalidJson = await makeRequest(app, 'PUT', `/v1/channels/${channelId}/whitelist`, {
    token: owner.token,
    rawBody: '{',
    headers: { 'Content-Type': 'application/json' },
  });
  await expectError(invalidJson, 400, 'bad_request');

  // Empty replacement clears the whitelist.
  const cleared = await putWhitelist(owner.token, { channelId, userIds: [] });
  assert.equal(cleared.status, 200);
  assert.deepEqual(await readJson(cleared), { channelId, userIds: [] });
  const remaining = await db
    .prepare('SELECT COUNT(*) AS c FROM channel_whitelist WHERE channel_id = ?')
    .bind(channelId)
    .first();
  assert.equal(Number(remaining.c), 0);

  const audits = await db
    .prepare("SELECT COUNT(*) AS c FROM audit_logs WHERE action = 'channel.whitelist.update' AND result = 'success'")
    .first();
  assert.ok(Number(audits.c) >= 4);
});
