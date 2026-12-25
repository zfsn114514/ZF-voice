// LiveKit token route tests (src/routes/livekit.js).
// Verifies server-derived capabilities, HS256 JWT signature, authorization
// matrix, moderation enforcement, TTL bounds and idempotent replay.

import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';

import { createApp } from '../src/app.js';
import { registerLiveKitRoutes } from '../src/routes/livekit.js';
import { uuidv7, randomToken } from '../src/auth/tokens.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';
const API_KEY = 'lk_test_key';
const API_SECRET = 'test-secret-that-is-long-enough-0123456789';
const ENV = { LIVEKIT_API_KEY: API_KEY, LIVEKIT_API_SECRET: API_SECRET };
const WSS_URL = 'wss://voice.example.test';
const ICE_SERVERS = [{ urls: ['stun:stun.example.test:3478'] }];

const LIVEKIT_KEYS = [
  'token', 'url', 'roomName', 'serverId', 'channelId', 'userId',
  'canPublish', 'canSubscribe', 'canPublishData', 'canUpdateOwnMetadata',
  'expiresAt', 'issuedAt', 'iceServers',
].sort();

function decodeJwtPart(part) {
  return JSON.parse(Buffer.from(part, 'base64url').toString('utf8'));
}

function verifyJwt(token) {
  const parts = token.split('.');
  assert.equal(parts.length, 3);
  const [headerPart, payloadPart, signaturePart] = parts;
  const expectedSignature = createHmac('sha256', API_SECRET)
    .update(`${headerPart}.${payloadPart}`)
    .digest('base64url');
  assert.equal(signaturePart, expectedSignature);
  return {
    header: decodeJwtPart(headerPart),
    payload: decodeJwtPart(payloadPart),
  };
}

function createTestApp(db, clock = createClock(T0)) {
  return createApp({
    db,
    now: clock.now,
    registerRoutes: (router, deps) => registerLiveKitRoutes(router, deps),
  });
}

async function seedServer(db, ownerAccountId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  const now = overrides.now ?? T0;
  const iceJson = overrides.iceServersJson ?? JSON.stringify(ICE_SERVERS);
  await db
    .prepare(
      `INSERT INTO servers
         (id, owner_account_id, name, secret_hash, status, max_channels, livekit_url, ice_servers_json, created_at, updated_at, deleted_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      ownerAccountId,
      overrides.name ?? 'Test Server',
      'a'.repeat(64),
      overrides.status ?? 'active',
      overrides.maxChannels ?? 50,
      overrides.livekitUrl === undefined ? WSS_URL : overrides.livekitUrl,
      iceJson,
      now,
      now,
      overrides.deletedAt ?? null,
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
      T0,
      T0,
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
      T0,
      T0,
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

async function seedAccountWithSession(db, overrides = {}) {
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

function requestToken(app, token, channelId, options = {}) {
  const headers = {};
  if (options.key !== null) headers['Idempotency-Key'] = options.key ?? uuidv7();
  if (options.headers) Object.assign(headers, options.headers);
  return makeRequest(app, 'POST', `/v1/channels/${channelId}/livekit-token`, {
    token,
    body: options.body,
    rawBody: options.rawBody,
    headers,
    env: Object.prototype.hasOwnProperty.call(options, 'env') ? options.env : ENV,
  });
}

// ---------------------------------------------------------------------------
// Success path & JWT claims
// ---------------------------------------------------------------------------

test('issues a verifiable HS256 LiveKit token with server-derived identity, room and capabilities', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db, { displayName: 'Alice Owner' });
  const member = await seedAccountWithSession(db, { displayName: 'Bob Member' });
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, member.accountId, { role: 'member' });
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'lobby' });

  const res = await requestToken(app, member.token, channelId);
  assert.equal(res.status, 200);
  assert.equal(res.headers.get('X-Protocol-Version'), '1');
  assert.ok(res.headers.get('X-Request-Id'));
  assert.ok(res.headers.get('X-RateLimit-Limit'));
  assert.ok(res.headers.get('X-RateLimit-Remaining'));
  assert.ok(res.headers.get('X-RateLimit-Reset'));
  assert.equal(res.headers.get('Cache-Control'), 'no-store');

  const body = await readJson(res);
  assert.deepEqual(Object.keys(body).sort(), LIVEKIT_KEYS);
  const roomName = `srv-${serverId}-chn-${channelId}`;
  assert.equal(body.url, WSS_URL);
  assert.equal(body.roomName, roomName);
  assert.equal(body.serverId, serverId);
  assert.equal(body.channelId, channelId);
  assert.equal(body.userId, member.accountId);
  assert.equal(body.canPublish, true);
  assert.equal(body.canSubscribe, true);
  assert.equal(body.canPublishData, true);
  assert.equal(body.canUpdateOwnMetadata, true);
  assert.deepEqual(body.iceServers, ICE_SERVERS);
  assert.equal(body.issuedAt, T0);
  assert.equal(body.expiresAt, '2026-12-25T08:10:00.000Z');
  assert.equal(typeof body.token, 'string');
  assert.ok(body.token.length >= 16 && body.token.length <= 4096);

  // Verify signature + claims with node:crypto (independent of src/auth/livekit.js).
  const { header, payload } = verifyJwt(body.token);
  assert.deepEqual(header, { alg: 'HS256', typ: 'JWT' });
  const nbf = Math.floor(new Date(T0).getTime() / 1000);
  assert.equal(payload.iss, API_KEY);
  assert.equal(payload.sub, member.accountId);
  assert.equal(payload.name, 'Bob Member');
  assert.equal(payload.nbf, nbf);
  assert.equal(payload.exp, nbf + 600);
  assert.deepEqual(payload.video, {
    roomJoin: true,
    room: roomName,
    canPublish: true,
    canSubscribe: true,
    canPublishData: true,
  });
  // No credentials or secrets leak into the response.
  assert.equal(JSON.stringify(body).includes(API_SECRET), false);

  // Requested TTL boundaries: 60 accepted, 900 accepted, explicit 300 accepted.
  const ttl300 = await requestToken(app, member.token, channelId, { body: { requestedTtlSeconds: 300 } });
  assert.equal(ttl300.status, 200);
  const ttl300Body = await readJson(ttl300);
  const ttl300Payload = verifyJwt(ttl300Body.token).payload;
  assert.equal(ttl300Payload.exp - ttl300Payload.nbf, 300);
  assert.equal(ttl300Body.expiresAt, new Date((nbf + 300) * 1000).toISOString());

  const ttl60 = await requestToken(app, member.token, channelId, { body: { requestedTtlSeconds: 60 } });
  assert.equal(ttl60.status, 200);
  assert.equal(verifyJwt((await readJson(ttl60)).token).payload.exp - nbf, 60);

  const ttl900 = await requestToken(app, member.token, channelId, { body: { requestedTtlSeconds: 900 } });
  assert.equal(ttl900.status, 200);
  const ttl900Body = await readJson(ttl900);
  assert.equal(verifyJwt(ttl900Body.token).payload.exp - nbf, 900);
  assert.equal(ttl900Body.expiresAt, new Date((nbf + 900) * 1000).toISOString());

  const emptyBody = await requestToken(app, member.token, channelId, { body: {} });
  assert.equal(emptyBody.status, 200);
  assert.equal(verifyJwt((await readJson(emptyBody)).token).payload.exp - nbf, 600);
});

test('validates requestedTtlSeconds bounds and rejects unknown body fields', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db);
  const serverId = await seedServer(db, owner.accountId);
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'lobby' });

  for (const ttl of [59, 0, -1, 901, 1000, 600.5, '600', null, true]) {
    const res = await requestToken(app, owner.token, channelId, { body: { requestedTtlSeconds: ttl } });
    const error = await expectError(res, 400, 'validation_error');
    assert.equal(error.error.details.field, 'body.requestedTtlSeconds', String(ttl));
  }
  const unknownField = await requestToken(app, owner.token, channelId, { body: { canPublish: false } });
  const unknownError = await expectError(unknownField, 400, 'validation_error');
  assert.equal(unknownError.error.details.field, 'body.canPublish');

  const arrayBody = await requestToken(app, owner.token, channelId, { rawBody: '[]', headers: { 'Content-Type': 'application/json' } });
  await expectError(arrayBody, 400, 'validation_error');

  const badJson = await requestToken(app, owner.token, channelId, { rawBody: '{', headers: { 'Content-Type': 'application/json' } });
  await expectError(badJson, 400, 'bad_request');

  // Failed validations must not consume the idempotency key.
  const key = uuidv7();
  const bad = await requestToken(app, owner.token, channelId, { body: { requestedTtlSeconds: 901 }, key });
  await expectError(bad, 400, 'validation_error');
  const good = await requestToken(app, owner.token, channelId, { body: { requestedTtlSeconds: 120 }, key });
  assert.equal(good.status, 200);
  assert.equal(good.headers.get('Idempotency-Replayed'), null);
});

// ---------------------------------------------------------------------------
// Auth / idempotency key / credential config
// ---------------------------------------------------------------------------

test('requires a valid session and Idempotency-Key and validates channelId', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db);
  const serverId = await seedServer(db, owner.accountId);
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'lobby' });

  await expectError(await requestToken(app, undefined, channelId), 401, 'unauthorized');
  await expectError(await requestToken(app, randomToken(), channelId), 401, 'unauthorized');
  await expectError(
    await requestToken(app, owner.token, channelId, {
      headers: { Authorization: 'Basic dXNlcjpwYXNz' },
    }),
    401,
    'unauthorized',
  );

  const missingKey = await requestToken(app, owner.token, channelId, { key: null });
  const missingKeyBody = await expectError(missingKey, 400, 'bad_request');
  assert.equal(missingKeyBody.error.details.field, 'header.Idempotency-Key');
  await expectError(await requestToken(app, owner.token, channelId, { key: 'not-a-uuid' }), 400, 'bad_request');

  const badChannel = await expectError(await requestToken(app, owner.token, 'bad-channel', {}), 400, 'validation_error');
  assert.equal(badChannel.error.details.field, 'path.channelId');
});

test('returns 503 service_unavailable without leaking secrets when LiveKit signing is not configured', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db);
  const serverId = await seedServer(db, owner.accountId);
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'lobby' });

  for (const env of [{}, null, { LIVEKIT_API_KEY: API_KEY }, { LIVEKIT_API_SECRET: API_SECRET }, { LIVEKIT_API_KEY: API_KEY, LIVEKIT_API_SECRET: 'too-short' }]) {
    const res = await requestToken(app, owner.token, channelId, { env });
    const body = await expectError(res, 503, 'service_unavailable');
    assert.equal(JSON.stringify(body).includes(API_SECRET), false);
  }

  // Nothing was persisted as a successful idempotency result on failure.
  const rows = await db.prepare('SELECT COUNT(*) AS c FROM idempotency_keys').first();
  assert.equal(Number(rows.c), 0);
});

// ---------------------------------------------------------------------------
// Authorization matrix
// ---------------------------------------------------------------------------

test('rejects non-members, cross-server callers, unknown/deleted/suspended resources with 403/404', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db);
  const member = await seedAccountWithSession(db);
  const outsider = await seedAccountWithSession(db);
  const ownerB = await seedAccountWithSession(db);
  const ownerS = await seedAccountWithSession(db);
  const ownerD = await seedAccountWithSession(db);

  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, member.accountId, { role: 'member' });
  await seedServer(db, ownerB.accountId, { name: 'Server B' });
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'lobby' });
  const deletedChannelId = await seedChannel(db, serverId, owner.accountId, {
    name: 'deleted',
    status: 'deleted',
    deletedAt: T0,
  });
  const suspendedServerId = await seedServer(db, ownerS.accountId, { name: 'Suspended Server' });
  const suspendedChannelId = await seedChannel(db, suspendedServerId, ownerS.accountId, { name: 'frozen' });
  await db.prepare("UPDATE servers SET status = 'suspended' WHERE id = ?").bind(suspendedServerId).run();
  const deletedServerId = await seedServer(db, ownerD.accountId, { name: 'Deleted Server' });
  const deletedServerChannelId = await seedChannel(db, deletedServerId, ownerD.accountId, { name: 'gone' });
  await db
    .prepare("UPDATE servers SET status = 'deleted', deleted_at = ? WHERE id = ?")
    .bind(T0, deletedServerId)
    .run();

  // Non-member of the server -> 403; admin of a different server -> 403.
  await expectError(await requestToken(app, outsider.token, channelId), 403, 'forbidden');
  await expectError(await requestToken(app, ownerB.token, channelId), 403, 'forbidden');
  // Server member succeeds.
  assert.equal((await requestToken(app, member.token, channelId)).status, 200);

  // Unknown / deleted / non-UUID channel.
  await expectError(await requestToken(app, member.token, uuidv7()), 404, 'not_found');
  await expectError(await requestToken(app, member.token, deletedChannelId), 404, 'not_found');
  await expectError(await requestToken(app, owner.token, 'not-a-uuid'), 400, 'validation_error');

  // Suspended server -> 403; deleted server -> 404.
  await expectError(await requestToken(app, ownerS.token, suspendedChannelId), 403, 'forbidden');
  await expectError(await requestToken(app, ownerD.token, deletedServerChannelId), 404, 'not_found');

  // Server without a wss:// LiveKit endpoint cannot issue a usable token.
  const noUrlOwner = await seedAccountWithSession(db);
  const noUrlServer = await seedServer(db, noUrlOwner.accountId, { name: 'No URL Server', livekitUrl: null });
  const noUrlChannel = await seedChannel(db, noUrlServer, noUrlOwner.accountId, { name: 'lobby' });
  await expectError(await requestToken(app, noUrlOwner.token, noUrlChannel), 503, 'service_unavailable');
});

test('private, password-protected, whitelist and full channels require channel membership (moderators exempt)', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db);
  const admin = await seedAccountWithSession(db);
  const member1 = await seedAccountWithSession(db);
  const member2 = await seedAccountWithSession(db);
  const member3 = await seedAccountWithSession(db);
  const member4 = await seedAccountWithSession(db);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, admin.accountId, { role: 'admin' });
  await addServerMember(db, serverId, member1.accountId, { role: 'member' });
  await addServerMember(db, serverId, member2.accountId, { role: 'member' });
  await addServerMember(db, serverId, member3.accountId, { role: 'member' });
  await addServerMember(db, serverId, member4.accountId, { role: 'member' });

  const privateCh = await seedChannel(db, serverId, owner.accountId, { name: 'private', visibility: 'private' });
  const passwordCh = await seedChannel(db, serverId, owner.accountId, {
    name: 'password',
    passwordHash: 'pbkdf2-sha256$100000$c2FsdA$aGFzaA',
  });
  const whitelistCh = await seedChannel(db, serverId, owner.accountId, { name: 'whitelist', whitelistEnabled: true });
  const fullCh = await seedChannel(db, serverId, owner.accountId, { name: 'full', maxMembers: 2 });
  const archivedCh = await seedChannel(db, serverId, owner.accountId, { name: 'archived', status: 'archived' });
  await seedChannelMember(db, serverId, fullCh, owner.accountId, { joinedAt: T0 });
  await seedChannelMember(db, serverId, fullCh, member4.accountId, { joinedAt: T0 });

  // Private: non-joined server member rejected; channel member allowed; admin exempt.
  await expectError(await requestToken(app, member1.token, privateCh), 403, 'forbidden');
  assert.equal((await requestToken(app, admin.token, privateCh)).status, 200);
  await seedChannelMember(db, serverId, privateCh, member1.accountId);
  assert.equal((await requestToken(app, member1.token, privateCh)).status, 200);

  // Password-protected: must have joined the channel first.
  await expectError(await requestToken(app, member2.token, passwordCh), 403, 'forbidden');
  assert.equal((await requestToken(app, admin.token, passwordCh)).status, 200);
  await seedChannelMember(db, serverId, passwordCh, member2.accountId);
  assert.equal((await requestToken(app, member2.token, passwordCh)).status, 200);

  // Whitelist-enabled: must have joined (join performs the whitelist check).
  await expectError(await requestToken(app, member3.token, whitelistCh), 403, 'forbidden');
  await seedChannelMember(db, serverId, whitelistCh, member3.accountId);
  assert.equal((await requestToken(app, member3.token, whitelistCh)).status, 200);

  // Full channel: non-member rejected; an existing member still gets a token.
  await expectError(await requestToken(app, member2.token, fullCh), 403, 'forbidden');
  assert.equal((await requestToken(app, member4.token, fullCh)).status, 200);
  assert.equal((await requestToken(app, owner.token, fullCh)).status, 200);

  // maxMembers = NULL is unlimited even with many channel members.
  const unlimitedCh = await seedChannel(db, serverId, owner.accountId, { name: 'unlimited', maxMembers: null });
  for (const acc of [owner, admin, member1, member2, member3]) {
    await seedChannelMember(db, serverId, unlimitedCh, acc.accountId);
  }
  assert.equal((await requestToken(app, member4.token, unlimitedCh)).status, 200);

  // Archived channel -> 403.
  await expectError(await requestToken(app, member1.token, archivedCh), 403, 'forbidden');
});

// ---------------------------------------------------------------------------
// Ban / mute moderation
// ---------------------------------------------------------------------------

test('banned users are rejected; muted users receive canPublish=false tokens', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db);
  const bannedStatus = await seedAccountWithSession(db);
  const bannedFuture = await seedAccountWithSession(db);
  const bannedPast = await seedAccountWithSession(db);
  const mutedUser = await seedAccountWithSession(db);
  const channelMutedUser = await seedAccountWithSession(db);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, bannedStatus.accountId, { status: 'banned' });
  await addServerMember(db, serverId, bannedFuture.accountId, { bannedUntil: '2027-01-01T00:00:00.000Z' });
  await addServerMember(db, serverId, bannedPast.accountId, { bannedUntil: '2026-01-01T00:00:00.000Z' });
  await addServerMember(db, serverId, mutedUser.accountId, { mutedUntil: '2027-01-01T00:00:00.000Z' });
  await addServerMember(db, serverId, channelMutedUser.accountId, { role: 'member' });
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'lobby' });

  // Banned (status or active ban window): no token at all.
  await expectError(await requestToken(app, bannedStatus.token, channelId), 403, 'forbidden');
  await expectError(await requestToken(app, bannedFuture.token, channelId), 403, 'forbidden');
  // Expired ban: token with normal publishing rights.
  const pastRes = await requestToken(app, bannedPast.token, channelId);
  assert.equal(pastRes.status, 200);
  const pastBody = await readJson(pastRes);
  assert.equal(pastBody.canPublish, true);
  assert.equal(verifyJwt(pastBody.token).payload.video.canPublish, true);

  // Server-level mute: token issued but canPublish/canPublishData = false.
  const mutedRes = await requestToken(app, mutedUser.token, channelId);
  assert.equal(mutedRes.status, 200);
  const mutedBody = await readJson(mutedRes);
  assert.equal(mutedBody.canPublish, false);
  assert.equal(mutedBody.canSubscribe, true);
  assert.equal(mutedBody.canPublishData, false);
  const mutedJwt = verifyJwt(mutedBody.token);
  assert.equal(mutedJwt.payload.sub, mutedUser.accountId);
  assert.deepEqual(mutedJwt.payload.video, {
    roomJoin: true,
    room: `srv-${serverId}-chn-${channelId}`,
    canPublish: false,
    canSubscribe: true,
    canPublishData: false,
  });

  // Channel-level mute also disables publishing.
  await seedChannelMember(db, serverId, channelId, channelMutedUser.accountId, {
    joinedAt: T0,
    mutedUntil: '2027-03-01T00:00:00.000Z',
  });
  const channelMutedRes = await requestToken(app, channelMutedUser.token, channelId);
  assert.equal(channelMutedRes.status, 200);
  const channelMutedBody = await readJson(channelMutedRes);
  assert.equal(channelMutedBody.canPublish, false);
  assert.equal(verifyJwt(channelMutedBody.token).payload.video.canPublish, false);

  // Even the server owner is muted while a mute window is active.
  await db
    .prepare('UPDATE server_memberships SET muted_until_at = ? WHERE server_id = ? AND account_id = ?')
    .bind('2027-01-01T00:00:00.000Z', serverId, owner.accountId)
    .run();
  const ownerMutedRes = await requestToken(app, owner.token, channelId);
  assert.equal(ownerMutedRes.status, 200);
  assert.equal((await readJson(ownerMutedRes)).canPublish, false);
});

// ---------------------------------------------------------------------------
// Idempotency
// ---------------------------------------------------------------------------

test('idempotent replay returns the identical stored token and rejects payload reuse', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createTestApp(db, clock);
  const owner = await seedAccountWithSession(db);
  const member1 = await seedAccountWithSession(db);
  const member2 = await seedAccountWithSession(db);
  const serverId = await seedServer(db, owner.accountId);
  await addServerMember(db, serverId, member1.accountId, { role: 'member' });
  await addServerMember(db, serverId, member2.accountId, { role: 'member' });
  const channelId = await seedChannel(db, serverId, owner.accountId, { name: 'lobby' });

  const key = uuidv7();
  const first = await requestToken(app, member1.token, channelId, { body: {}, key });
  assert.equal(first.status, 200);
  const firstBody = await readJson(first);
  assert.equal(first.headers.get('Idempotency-Replayed'), null);

  clock.advance(120);
  const replay = await requestToken(app, member1.token, channelId, { body: {}, key });
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  const replayBody = await readJson(replay);
  assert.deepEqual(replayBody, firstBody);
  assert.equal(replayBody.token, firstBody.token);
  assert.equal(replayBody.expiresAt, firstBody.expiresAt);
  // Replay did not re-sign at the later clock time.
  assert.equal(replayBody.issuedAt, T0);
  clock.set(T0);

  // Same key, different payload -> idempotency_conflict.
  await expectError(
    await requestToken(app, member1.token, channelId, { body: { requestedTtlSeconds: 300 }, key }),
    409,
    'idempotency_conflict',
  );

  // Same key is scoped per account: another user gets a fresh token.
  const otherUser = await requestToken(app, member2.token, channelId, { body: {}, key });
  assert.equal(otherUser.status, 200);
  assert.equal(otherUser.headers.get('Idempotency-Replayed'), null);
  const otherBody = await readJson(otherUser);
  assert.notEqual(otherBody.token, firstBody.token);
  assert.equal(otherBody.userId, member2.accountId);

  const stored = await db
    .prepare('SELECT scope, account_id, key, response_status FROM idempotency_keys WHERE scope = ? AND key = ?')
    .bind('livekit.token', key)
    .all();
  assert.equal(stored.results.length, 2);
  for (const row of stored.results) {
    assert.equal(row.response_status, 200);
  }
});
