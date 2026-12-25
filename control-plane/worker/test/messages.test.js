// Tests for chat message routes (contract docs/contracts/paths/chat.yaml):
// list/pagination, post validation + idempotency + attachments, delete
// authorization, private channels, bans and rate limiting.

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import { registerMessageRoutes } from '../src/routes/messages.js';
import { registerUploadRoutes } from '../src/routes/uploads.js';
import { sha256Hex, uuidv7 } from '../src/auth/tokens.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';
const MESSAGE_KEYS = [
  'attachmentIds',
  'channelId',
  'content',
  'createdAt',
  'deletedAt',
  'editedAt',
  'messageId',
  'senderDisplayName',
  'senderId',
  'serverId',
];

// ---------------------------------------------------------------------------
// Local seed helpers (shared helpers are read-only in this task)
// ---------------------------------------------------------------------------

function makeApp(db, clock) {
  return createApp({
    db,
    now: clock.now,
    registerRoutes: (router, deps) => {
      registerMessageRoutes(router, deps);
      registerUploadRoutes(router, deps);
    },
  });
}

async function addServerMember(db, serverId, accountId, role = 'member', overrides = {}) {
  await db
    .prepare(
      `INSERT INTO server_memberships
         (id, server_id, account_id, role, status, banned_until_at, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      uuidv7(),
      serverId,
      accountId,
      role,
      overrides.status ?? 'active',
      overrides.bannedUntilAt ?? null,
      T0,
      T0,
    )
    .run();
}

async function seedServer(db, ownerId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  await db
    .prepare(
      `INSERT INTO servers
         (id, owner_account_id, name, secret_hash, status, public_endpoint, livekit_url,
          max_upload_bytes_per_user, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'active', ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      ownerId,
      overrides.name ?? `Srv-${id.slice(-12)}`,
      overrides.secretHash ?? 'a'.repeat(64),
      overrides.publicEndpoint === undefined ? 'https://voice.example.com' : overrides.publicEndpoint,
      overrides.livekitUrl === undefined ? 'wss://voice.example.com' : overrides.livekitUrl,
      overrides.maxUploadBytesPerUser ?? 5000000000,
      T0,
      T0,
    )
    .run();
  await addServerMember(db, id, ownerId, 'owner');
  return id;
}

async function seedChannel(db, serverId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  await db
    .prepare(
      `INSERT INTO channels
         (id, server_id, name, description, visibility, whitelist_enabled, max_members,
          status, created_at, updated_at)
       VALUES (?, ?, ?, '', ?, ?, 100, 'active', ?, ?)`,
    )
    .bind(
      id,
      serverId,
      overrides.name ?? `ch-${id.slice(-10)}`,
      overrides.visibility ?? 'public',
      overrides.whitelistEnabled ? 1 : 0,
      T0,
      T0,
    )
    .run();
  return id;
}

async function addChannelMember(db, serverId, channelId, accountId) {
  await db
    .prepare(
      `INSERT INTO channel_members (server_id, channel_id, account_id, joined_at)
       VALUES (?, ?, ?, ?)`,
    )
    .bind(serverId, channelId, accountId, T0)
    .run();
}

async function addWhitelistEntry(db, serverId, channelId, accountId) {
  await db
    .prepare(
      `INSERT INTO channel_whitelist (server_id, channel_id, account_id, created_at)
       VALUES (?, ?, ?, ?)`,
    )
    .bind(serverId, channelId, accountId, T0)
    .run();
}

async function seedAttachment(db, serverId, channelId, uploaderId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  const status = overrides.status ?? 'committed';
  const createdAt = overrides.createdAt ?? T0;
  const committedAt = status === 'committed' ? (overrides.committedAt ?? createdAt) : null;
  await db
    .prepare(
      `INSERT INTO attachment_metadata
         (id, server_id, channel_id, uploader_account_id, message_id, file_name, mime_type,
          size_bytes, sha256, storage_key, status, created_at, committed_at, deleted_at, expires_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      serverId,
      channelId,
      uploaderId,
      overrides.messageId ?? null,
      overrides.fileName ?? 'notes.pdf',
      overrides.mimeType ?? 'application/pdf',
      overrides.sizeBytes ?? 1024,
      overrides.sha256 ?? 'a'.repeat(64),
      overrides.storageKey ?? 'host-internal/storage-key',
      status,
      createdAt,
      committedAt,
      overrides.deletedAt ?? null,
      overrides.expiresAt ?? null,
    )
    .run();
  return id;
}

async function seedMessage(db, options) {
  const {
    serverId,
    channelId,
    senderId,
    content = 'hello',
    createdAt = T0,
    expiresAt = '2027-01-01T00:00:00.000Z',
    status = 'active',
    editedAt = null,
    deletedAt = null,
  } = options;
  const id = options.id ?? uuidv7(new Date(createdAt).getTime());
  await db
    .prepare(
      `INSERT INTO messages
         (id, server_id, channel_id, sender_account_id, body, status, created_at, expires_at,
          edited_at, deleted_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      serverId,
      channelId,
      senderId,
      content,
      status,
      createdAt,
      expiresAt,
      editedAt,
      status === 'deleted' ? (deletedAt ?? createdAt) : deletedAt,
    )
    .run();
  return id;
}

/** Creates owner + public channel + one plain member session. */
async function seedWorld(db) {
  const ownerId = await seedAccount(db, { now: T0, displayName: 'Owner Alice' });
  const ownerSession = await seedSession(db, ownerId, { now: T0 });
  const serverId = await seedServer(db, ownerId);
  const channelId = await seedChannel(db, serverId, { name: 'general' });

  const memberId = await seedAccount(db, { now: T0, displayName: 'Member Bob' });
  const memberSession = await seedSession(db, memberId, { now: T0 });
  await addServerMember(db, serverId, memberId, 'member');

  return { ownerId, ownerSession, serverId, channelId, memberId, memberSession };
}

// ---------------------------------------------------------------------------
// POST /v1/channels/:channelId/messages
// ---------------------------------------------------------------------------

test('post message succeeds with exact contract fields and 90-day retention', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const key = uuidv7();

  const response = await makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
    token: memberSession.token,
    headers: { 'Idempotency-Key': key },
    body: { content: 'Hello from Windows!' },
  });
  assert.equal(response.status, 201);
  assert.equal(response.headers.get('Idempotency-Replayed'), null);
  assert.equal(response.headers.get('X-RateLimit-Limit'), '60');

  const body = await readJson(response);
  assert.deepEqual(Object.keys(body).sort(), MESSAGE_KEYS);
  assert.match(body.messageId, /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  assert.equal(body.channelId, channelId);
  assert.equal(body.serverId, serverId);
  assert.equal(body.senderId, memberId);
  assert.equal(body.senderDisplayName, 'Member Bob');
  assert.equal(body.content, 'Hello from Windows!');
  assert.deepEqual(body.attachmentIds, []);
  assert.equal(body.createdAt, T0);
  assert.equal(body.editedAt, null);
  assert.equal(body.deletedAt, null);

  const row = await db
    .prepare('SELECT * FROM messages WHERE id = ?')
    .bind(body.messageId)
    .first();
  assert.equal(row.status, 'active');
  assert.equal(row.sender_account_id, memberId);
  assert.equal(row.body, 'Hello from Windows!');
  assert.equal(row.idempotency_key, key);
  assert.equal(row.idempotency_key_hash, await sha256Hex(`messages:${channelId}:${key}`));
  assert.equal(new Date(row.expires_at).getTime() - new Date(row.created_at).getTime(), 90 * 86_400 * 1000);
});

test('message content boundary: 500 chars accepted, 501/empty/missing/unknown rejected', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { channelId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const post = (body, key = uuidv7()) =>
    makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
      token: memberSession.token,
      headers: { 'Idempotency-Key': key },
      body,
    });

  const exact = await post({ content: 'x'.repeat(500) });
  assert.equal(exact.status, 201);
  assert.equal((await readJson(exact)).content.length, 500);

  const tooLong = await post({ content: 'x'.repeat(501) });
  assert.equal(tooLong.status, 400);
  const tooLongBody = await readJson(tooLong);
  assert.equal(tooLongBody.error.code, 'validation_error');
  assert.equal(tooLongBody.error.details.field, 'body.content');

  for (const bad of [{ content: '' }, { content: '   ' }, {}, { content: 123 }, { content: 'ok', extra: true }, { content: 'ok', attachmentIds: 'nope' }]) {
    const res = await post(bad);
    assert.equal(res.status, 400, `expected 400 for ${JSON.stringify(bad)}`);
    assert.equal((await readJson(res)).error.code, 'validation_error');
  }

  const notObject = await makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
    token: memberSession.token,
    headers: { 'Idempotency-Key': uuidv7() },
    rawBody: '[1,2]',
  });
  assert.equal(notObject.status, 400);
  assert.equal((await readJson(notObject)).error.code, 'validation_error');
});

test('message post requires authentication, server membership and an unblocked account', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const post = (token) =>
    makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
      token,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { content: 'hi' },
    });

  const anon = await post(undefined);
  assert.equal(anon.status, 401);
  assert.equal((await readJson(anon)).error.code, 'unauthorized');

  const outsiderId = await seedAccount(db, { now: T0 });
  const outsiderSession = await seedSession(db, outsiderId, { now: T0 });
  const outsider = await post(outsiderSession.token);
  assert.equal(outsider.status, 403);
  assert.equal((await readJson(outsider)).error.code, 'forbidden');

  // Invalid / unknown channel ids.
  const badChannel = await makeRequest(app, 'POST', '/v1/channels/not-a-uuid/messages', {
    token: memberSession.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { content: 'hi' },
  });
  assert.equal(badChannel.status, 400);
  assert.equal((await readJson(badChannel)).error.code, 'validation_error');

  const missingChannel = await makeRequest(app, 'POST', `/v1/channels/${uuidv7()}/messages`, {
    token: memberSession.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { content: 'hi' },
  });
  assert.equal(missingChannel.status, 404);
  assert.equal((await readJson(missingChannel)).error.code, 'not_found');

  // Permanently banned / temporarily banned members are rejected.
  const bannedId = await seedAccount(db, { now: T0 });
  const bannedSession = await seedSession(db, bannedId, { now: T0 });
  await addServerMember(db, serverId, bannedId, 'member', { status: 'banned' });
  const banned = await post(bannedSession.token);
  assert.equal(banned.status, 403);
  assert.equal((await readJson(banned)).error.code, 'forbidden');

  const tempBannedId = await seedAccount(db, { now: T0 });
  const tempBannedSession = await seedSession(db, tempBannedId, { now: T0 });
  await addServerMember(db, serverId, tempBannedId, 'member', {
    bannedUntilAt: '2027-01-01T00:00:00.000Z',
  });
  const tempBanned = await post(tempBannedSession.token);
  assert.equal(tempBanned.status, 403);

  // The plain member should still be able to read the message list.
  const list = await makeRequest(app, 'GET', `/v1/channels/${channelId}/messages`, {
    token: memberSession.token,
  });
  assert.equal(list.status, 200);
  assert.equal(memberId.length > 0, true);
});

test('private channels and whitelist channels require channel membership', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  const privateChannelId = await seedChannel(db, serverId, { visibility: 'private' });
  const get = (channel, token = memberSession.token) =>
    makeRequest(app, 'GET', `/v1/channels/${channel}/messages`, { token });
  const post = (channel, token = memberSession.token) =>
    makeRequest(app, 'POST', `/v1/channels/${channel}/messages`, {
      token,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { content: 'hi' },
    });

  assert.equal((await get(privateChannelId)).status, 403);
  assert.equal((await post(privateChannelId)).status, 403);

  await addChannelMember(db, serverId, privateChannelId, memberId);
  assert.equal((await get(privateChannelId)).status, 200);
  assert.equal((await post(privateChannelId)).status, 201);

  const whitelistChannelId = await seedChannel(db, serverId, { whitelistEnabled: true });
  assert.equal((await get(whitelistChannelId)).status, 403);
  await addWhitelistEntry(db, serverId, whitelistChannelId, memberId);
  assert.equal((await get(whitelistChannelId)).status, 200);

  // Public channel stays readable for the plain channel member from seedWorld.
  assert.equal((await get(channelId)).status, 200);
});

test('message idempotency: replay, payload/principal conflict and missing key', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerSession, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const key = uuidv7();
  const post = (token, requestKey, body) =>
    makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
      token,
      headers: requestKey ? { 'Idempotency-Key': requestKey } : {},
      body,
    });

  const first = await post(memberSession.token, key, { content: 'repeat me' });
  assert.equal(first.status, 201);
  assert.equal(first.headers.get('Idempotency-Replayed'), null);
  const firstBody = await readJson(first);

  const replay = await post(memberSession.token, key, { content: 'repeat me' });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), firstBody);

  const count = await db
    .prepare('SELECT COUNT(*) AS n FROM messages WHERE channel_id = ?')
    .bind(channelId)
    .first();
  assert.equal(count.n, 1);

  // Same key + different payload -> idempotency_conflict.
  const differentContent = await post(memberSession.token, key, { content: 'changed' });
  assert.equal(differentContent.status, 409);
  assert.equal((await readJson(differentContent)).error.code, 'idempotency_conflict');

  // Same key + same payload + different principal -> idempotency_conflict.
  const otherPrincipal = await post(ownerSession.token, key, { content: 'repeat me' });
  assert.equal(otherPrincipal.status, 409);
  assert.equal((await readJson(otherPrincipal)).error.code, 'idempotency_conflict');

  // Same payload + different key -> a new message (no conflict).
  const newKey = await post(memberSession.token, uuidv7(), { content: 'repeat me' });
  assert.equal(newKey.status, 201);
  const newKeyBody = await readJson(newKey);
  assert.notEqual(newKeyBody.messageId, firstBody.messageId);

  // Missing / malformed Idempotency-Key -> 400 bad_request.
  const missing = await post(memberSession.token, null, { content: 'no key' });
  assert.equal(missing.status, 400);
  assert.equal((await readJson(missing)).error.code, 'bad_request');

  const malformed = await post(memberSession.token, 'not-a-uuid', { content: 'bad key' });
  assert.equal(malformed.status, 400);
  assert.equal((await readJson(malformed)).error.code, 'bad_request');

  // Same key in a different channel (same user) does not collide.
  const channel2 = await seedChannel(db, serverId, { name: 'second' });
  const otherChannel = await makeRequest(app, 'POST', `/v1/channels/${channel2}/messages`, {
    token: memberSession.token,
    headers: { 'Idempotency-Key': key },
    body: { content: 'repeat me' },
  });
  assert.equal(otherChannel.status, 201);
  assert.ok(memberId);
});

test('message attachments: same-channel committed attachment links and replays', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const attachmentId = await seedAttachment(db, serverId, channelId, memberId);
  const key = uuidv7();
  const post = (requestKey, body, token = memberSession.token) =>
    makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
      token,
      headers: { 'Idempotency-Key': requestKey },
      body,
    });

  const created = await post(key, { content: 'with file', attachmentIds: [attachmentId] });
  assert.equal(created.status, 201);
  const message = await readJson(created);
  assert.deepEqual(message.attachmentIds, [attachmentId]);

  const link = await db
    .prepare('SELECT message_id FROM attachment_metadata WHERE id = ?')
    .bind(attachmentId)
    .first();
  assert.equal(link.message_id, message.messageId);

  const replay = await post(key, { content: 'with file', attachmentIds: [attachmentId] });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), message);

  // Same key with a different attachment set -> conflict.
  const conflict = await post(key, { content: 'with file', attachmentIds: [] });
  assert.equal(conflict.status, 409);
  assert.equal((await readJson(conflict)).error.code, 'idempotency_conflict');

  // List includes the attachment id.
  const list = await makeRequest(app, 'GET', `/v1/channels/${channelId}/messages`, {
    token: memberSession.token,
  });
  const page = await readJson(list);
  assert.equal(page.items.length, 1);
  assert.deepEqual(page.items[0].attachmentIds, [attachmentId]);
});

test('message attachments: cross-channel, cross-server, pending, deleted and double-link rejected', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { ownerId, serverId, channelId, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const otherChannelId = await seedChannel(db, serverId, { name: 'other' });
  const otherOwnerId = await seedAccount(db, { now: T0 });
  const otherServerId = await seedServer(db, otherOwnerId, { name: 'Second Server' });
  const otherServerChannelId = await seedChannel(db, otherServerId, { name: 'general' });

  const post = (body) =>
    makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
      token: memberSession.token,
      headers: { 'Idempotency-Key': uuidv7() },
      body,
    });

  const crossChannel = await seedAttachment(db, serverId, otherChannelId, memberId);
  const crossChannelRes = await post({ content: 'x', attachmentIds: [crossChannel] });
  assert.equal(crossChannelRes.status, 403);
  assert.equal((await readJson(crossChannelRes)).error.code, 'forbidden');

  const crossServer = await seedAttachment(db, otherServerId, otherServerChannelId, memberId);
  const crossServerRes = await post({ content: 'x', attachmentIds: [crossServer] });
  assert.equal(crossServerRes.status, 403);
  assert.equal((await readJson(crossServerRes)).error.code, 'forbidden');

  const missing = await post({ content: 'x', attachmentIds: [uuidv7()] });
  assert.equal(missing.status, 404);
  assert.equal((await readJson(missing)).error.code, 'not_found');

  const pending = await seedAttachment(db, serverId, channelId, memberId, { status: 'pending' });
  const pendingRes = await post({ content: 'x', attachmentIds: [pending] });
  assert.equal(pendingRes.status, 409);
  assert.equal((await readJson(pendingRes)).error.code, 'conflict');

  const deleted = await seedAttachment(db, serverId, channelId, memberId, {
    status: 'deleted',
    deletedAt: T0,
  });
  const deletedRes = await post({ content: 'x', attachmentIds: [deleted] });
  assert.equal(deletedRes.status, 409);
  assert.equal((await readJson(deletedRes)).error.code, 'conflict');

  const existingMessageId = await seedMessage(db, {
    serverId,
    channelId,
    senderId: memberId,
    content: 'already linked',
  });
  const linked = await seedAttachment(db, serverId, channelId, memberId, {
    messageId: existingMessageId,
  });
  const linkedRes = await post({ content: 'x', attachmentIds: [linked] });
  assert.equal(linkedRes.status, 409);
  assert.equal((await readJson(linkedRes)).error.code, 'conflict');

  const invalidId = await post({ content: 'x', attachmentIds: ['not-a-uuid'] });
  assert.equal(invalidId.status, 400);
  assert.equal((await readJson(invalidId)).error.code, 'validation_error');

  const twoAttachments = await post({
    content: 'x',
    attachmentIds: [uuidv7(), uuidv7()],
  });
  assert.equal(twoAttachments.status, 400);
  assert.equal((await readJson(twoAttachments)).error.code, 'validation_error');
});

// ---------------------------------------------------------------------------
// GET /v1/channels/:channelId/messages
// ---------------------------------------------------------------------------

test('message list paginates newest-first with cursor, excluding deleted/expired/other channels', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const otherChannelId = await seedChannel(db, serverId, { name: 'other-list' });

  const m1 = await seedMessage(db, { serverId, channelId, senderId: memberId, content: 'm1', createdAt: '2026-12-25T07:59:00.000Z' });
  const m2 = await seedMessage(db, { serverId, channelId, senderId: memberId, content: 'm2', createdAt: '2026-12-25T07:59:10.000Z' });
  const m3 = await seedMessage(db, {
    serverId,
    channelId,
    senderId: memberId,
    content: 'm3',
    createdAt: '2026-12-25T07:59:20.000Z',
    editedAt: '2026-12-25T07:59:25.000Z',
  });
  const m4 = await seedMessage(db, { serverId, channelId, senderId: memberId, content: 'm4', createdAt: '2026-12-25T07:59:30.000Z' });
  const m5 = await seedMessage(db, { serverId, channelId, senderId: memberId, content: 'm5', createdAt: '2026-12-25T07:59:40.000Z' });
  await seedMessage(db, {
    serverId,
    channelId,
    senderId: memberId,
    content: 'deleted',
    createdAt: '2026-12-25T07:58:00.000Z',
    status: 'deleted',
    deletedAt: '2026-12-25T07:58:30.000Z',
  });
  await seedMessage(db, {
    serverId,
    channelId,
    senderId: memberId,
    content: 'expired',
    createdAt: '2026-12-25T07:59:45.000Z',
    expiresAt: '2026-12-25T07:59:55.000Z',
  });
  await seedMessage(db, {
    serverId,
    channelId: otherChannelId,
    senderId: memberId,
    content: 'other-channel',
    createdAt: '2026-12-25T07:59:50.000Z',
  });

  const list = (query = '', token = memberSession.token, channel = channelId) =>
    makeRequest(app, 'GET', `/v1/channels/${channel}/messages${query}`, { token });

  const first = await list('?limit=2');
  assert.equal(first.status, 200);
  const page1 = await readJson(first);
  assert.deepEqual(Object.keys(page1).sort(), ['hasMore', 'items', 'nextCursor']);
  assert.deepEqual(page1.items.map((m) => m.content), ['m5', 'm4']);
  assert.equal(page1.hasMore, true);
  assert.equal(typeof page1.nextCursor, 'string');
  assert.deepEqual(Object.keys(page1.items[0]).sort(), MESSAGE_KEYS);
  assert.equal(page1.items[0].senderDisplayName, 'Member Bob');

  const second = await list(`?limit=2&cursor=${encodeURIComponent(page1.nextCursor)}`);
  const page2 = await readJson(second);
  assert.deepEqual(page2.items.map((m) => m.content), ['m3', 'm2']);
  assert.equal(page2.items[0].editedAt, '2026-12-25T07:59:25.000Z');
  assert.equal(page2.hasMore, true);

  const third = await list(`?limit=2&cursor=${encodeURIComponent(page2.nextCursor)}`);
  const page3 = await readJson(third);
  assert.deepEqual(page3.items.map((m) => m.content), ['m1']);
  assert.equal(page3.hasMore, false);
  assert.equal(page3.nextCursor, null);

  const seen = [...page1.items, ...page2.items, ...page3.items].map((m) => m.messageId);
  assert.deepEqual(new Set(seen), new Set([m1, m2, m3, m4, m5]));

  // Cursor is bound to principal and channel scope.
  const otherMemberId = await seedAccount(db, { now: T0 });
  const otherMemberSession = await seedSession(db, otherMemberId, { now: T0 });
  await addServerMember(db, serverId, otherMemberId, 'member');
  const otherPrincipal = await list(`?cursor=${encodeURIComponent(page1.nextCursor)}`, otherMemberSession.token);
  assert.equal(otherPrincipal.status, 400);
  assert.equal((await readJson(otherPrincipal)).error.code, 'bad_request');

  const otherChannel = await list(`?cursor=${encodeURIComponent(page1.nextCursor)}`, memberSession.token, otherChannelId);
  assert.equal(otherChannel.status, 400);
  assert.equal((await readJson(otherChannel)).error.code, 'bad_request');

  const garbageCursor = await list('?cursor=abcd');
  assert.equal(garbageCursor.status, 400);
  assert.equal((await readJson(garbageCursor)).error.code, 'bad_request');

  assert.equal((await list('?limit=0')).status, 400);
  const tooBig = await list('?limit=101');
  assert.equal(tooBig.status, 400);
  assert.equal((await readJson(tooBig)).error.code, 'validation_error');

  const anon = await makeRequest(app, 'GET', `/v1/channels/${channelId}/messages`);
  assert.equal(anon.status, 401);
  assert.equal((await readJson(anon)).error.code, 'unauthorized');
});

// ---------------------------------------------------------------------------
// DELETE /v1/channels/:channelId/messages/:messageId
// ---------------------------------------------------------------------------

test('delete message: author succeeds (soft delete + attachment unlink + audit), repeat is idempotent', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const messageId = await seedMessage(db, {
    serverId,
    channelId,
    senderId: memberId,
    content: 'to delete',
    createdAt: '2026-12-25T07:59:00.000Z',
  });
  const attachmentId = await seedAttachment(db, serverId, channelId, memberId, { messageId });

  const del = () =>
    makeRequest(app, 'DELETE', `/v1/channels/${channelId}/messages/${messageId}`, {
      token: memberSession.token,
    });

  const response = await del();
  assert.equal(response.status, 204);
  assert.equal(await response.text(), '');

  const row = await db.prepare('SELECT * FROM messages WHERE id = ?').bind(messageId).first();
  assert.equal(row.status, 'deleted');
  assert.equal(row.deleted_at, T0);
  assert.equal(typeof row.delete_reason, 'string');
  assert.ok(row.delete_reason.length > 0 && row.delete_reason.length <= 120);

  const attachment = await db
    .prepare('SELECT message_id FROM attachment_metadata WHERE id = ?')
    .bind(attachmentId)
    .first();
  assert.equal(attachment.message_id, null);

  const audit = await db
    .prepare("SELECT * FROM audit_logs WHERE action = 'message.delete' AND target_id = ?")
    .bind(messageId)
    .first();
  assert.ok(audit);
  assert.equal(audit.target_type, 'message');
  assert.equal(audit.result, 'success');
  assert.equal(audit.actor_account_id, memberId);
  assert.equal(audit.server_id, serverId);
  assert.equal(audit.channel_id, channelId);
  assert.ok(!audit.details_json.includes('to delete'));

  const list = await makeRequest(app, 'GET', `/v1/channels/${channelId}/messages`, {
    token: memberSession.token,
  });
  assert.equal((await readJson(list)).items.length, 0);

  // Second delete is an idempotent success and does not write another audit row.
  const again = await del();
  assert.equal(again.status, 204);
  const audits = await db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE action = 'message.delete' AND target_id = ?")
    .bind(messageId)
    .first();
  assert.equal(audits.n, 1);
});

test('delete message authorization: other member 403, server admin/owner allowed', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, memberId } = await seedWorld(db);
  const app = makeApp(db, clock);

  const messageId = await seedMessage(db, {
    serverId,
    channelId,
    senderId: memberId,
    content: 'author owns this',
    createdAt: '2026-12-25T07:59:00.000Z',
  });

  // Another plain member cannot delete it.
  const otherId = await seedAccount(db, { now: T0 });
  const otherSession = await seedSession(db, otherId, { now: T0 });
  await addServerMember(db, serverId, otherId, 'member');
  const forbidden = await makeRequest(app, 'DELETE', `/v1/channels/${channelId}/messages/${messageId}`, {
    token: otherSession.token,
  });
  assert.equal(forbidden.status, 403);
  assert.equal((await readJson(forbidden)).error.code, 'forbidden');

  // Server admin can moderate it.
  const adminId = await seedAccount(db, { now: T0 });
  const adminSession = await seedSession(db, adminId, { now: T0 });
  await addServerMember(db, serverId, adminId, 'admin');
  const byAdmin = await makeRequest(app, 'DELETE', `/v1/channels/${channelId}/messages/${messageId}`, {
    token: adminSession.token,
  });
  assert.equal(byAdmin.status, 204);

  // Server owner can moderate another author's message.
  const secondMessageId = await seedMessage(db, {
    serverId,
    channelId,
    senderId: memberId,
    content: 'owner moderates this',
    createdAt: '2026-12-25T07:59:10.000Z',
  });
  const ownerId = await db
    .prepare('SELECT owner_account_id FROM servers WHERE id = ?')
    .bind(serverId)
    .first();
  const ownerSession = await seedSession(db, ownerId.owner_account_id, { now: T0 });
  const byOwner = await makeRequest(
    app,
    'DELETE',
    `/v1/channels/${channelId}/messages/${secondMessageId}`,
    { token: ownerSession.token },
  );
  assert.equal(byOwner.status, 204);

  // Banned member cannot delete.
  const bannedId = await seedAccount(db, { now: T0 });
  const bannedSession = await seedSession(db, bannedId, { now: T0 });
  await addServerMember(db, serverId, bannedId, 'member', { status: 'banned' });
  const thirdMessageId = await seedMessage(db, {
    serverId,
    channelId,
    senderId: memberId,
    content: 'still active',
    createdAt: '2026-12-25T07:59:20.000Z',
  });
  const bannedDelete = await makeRequest(
    app,
    'DELETE',
    `/v1/channels/${channelId}/messages/${thirdMessageId}`,
    { token: bannedSession.token },
  );
  assert.equal(bannedDelete.status, 403);
});

test('delete message rejects cross-channel and cross-server message ids', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { ownerId, ownerSession, serverId, channelId, memberId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  const channelA = channelId;
  const channelB = await seedChannel(db, serverId, { name: 'channel-b' });
  const messageInB = await seedMessage(db, {
    serverId,
    channelId: channelB,
    senderId: memberId,
    content: 'lives in B',
    createdAt: '2026-12-25T07:59:00.000Z',
  });

  // Member (author) uses channel A's path with a message that lives in B -> 404.
  const crossChannel = await makeRequest(
    app,
    'DELETE',
    `/v1/channels/${channelA}/messages/${messageInB}`,
    { token: memberSession.token },
  );
  assert.equal(crossChannel.status, 404);
  assert.equal((await readJson(crossChannel)).error.code, 'not_found');

  // Message in server 1 must not be deletable through server 2's channel path.
  const otherOwnerId = await seedAccount(db, { now: T0 });
  const server2 = await seedServer(db, otherOwnerId, { name: 'Other Server' });
  const channel2 = await seedChannel(db, server2, { name: 'general' });
  const crossServer = await makeRequest(
    app,
    'DELETE',
    `/v1/channels/${channel2}/messages/${messageInB}`,
    { token: ownerSession.token },
  );
  assert.equal(crossServer.status, 403);

  // A message id from server 2 cannot be deleted through server 1's channel path.
  const messageInServer2 = await seedMessage(db, {
    serverId: server2,
    channelId: channel2,
    senderId: otherOwnerId,
    content: 'other server',
    createdAt: '2026-12-25T07:59:05.000Z',
  });
  const crossServerId = await makeRequest(
    app,
    'DELETE',
    `/v1/channels/${channelA}/messages/${messageInServer2}`,
    { token: ownerSession.token },
  );
  assert.equal(crossServerId.status, 404);
  assert.equal((await readJson(crossServerId)).error.code, 'not_found');

  // Outsider with a valid session cannot reach the message at all.
  const outsiderId = await seedAccount(db, { now: T0 });
  const outsiderSession = await seedSession(db, outsiderId, { now: T0 });
  const outsider = await makeRequest(
    app,
    'DELETE',
    `/v1/channels/${channelA}/messages/${messageInB}`,
    { token: outsiderSession.token },
  );
  assert.equal(outsider.status, 403);

  const stillActive = await db.prepare('SELECT status FROM messages WHERE id = ?').bind(messageInB).first();
  assert.equal(stillActive.status, 'active');

  const unknown = await makeRequest(
    app,
    'DELETE',
    `/v1/channels/${channelA}/messages/${uuidv7()}`,
    { token: memberSession.token },
  );
  assert.equal(unknown.status, 404);

  const invalidId = await makeRequest(app, 'DELETE', `/v1/channels/${channelA}/messages/nope`, {
    token: memberSession.token,
  });
  assert.equal(invalidId.status, 400);
  assert.equal((await readJson(invalidId)).error.code, 'validation_error');

  const anon = await makeRequest(app, 'DELETE', `/v1/channels/${channelA}/messages/${messageInB}`);
  assert.equal(anon.status, 401);
});

// ---------------------------------------------------------------------------
// Rate limiting
// ---------------------------------------------------------------------------

test('message posting is rate limited with 429 rate_limited and Retry-After', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { channelId, memberSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  for (let i = 0; i < 60; i += 1) {
    const response = await makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
      token: memberSession.token,
      headers: { 'Idempotency-Key': uuidv7() },
      body: { content: `msg ${i}` },
    });
    assert.equal(response.status, 201, `request ${i} should succeed`);
    assert.equal(response.headers.get('X-RateLimit-Limit'), '60');
  }
  const limited = await makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
    token: memberSession.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { content: 'over limit' },
  });
  assert.equal(limited.status, 429);
  const body = await readJson(limited);
  assert.equal(body.error.code, 'rate_limited');
  assert.equal(limited.headers.get('X-RateLimit-Remaining'), '0');
  assert.ok(Number(limited.headers.get('Retry-After')) >= 1);

  // Next fixed window resets the limiter.
  clock.advance(61);
  const afterReset = await makeRequest(app, 'POST', `/v1/channels/${channelId}/messages`, {
    token: memberSession.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { content: 'new window' },
  });
  assert.equal(afterReset.status, 201);
});
