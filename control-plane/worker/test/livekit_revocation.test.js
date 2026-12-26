// Route-level tests for LiveKit media revocation wired into kick / ban / mute /
// unmute. The admin client receives an injectable fetch recording every Twirp
// RPC; no real network is touched. Assertions cover:
//   - the correct Twirp endpoint and per-channel room body are invoked;
//   - the control-plane response status/body shape is unchanged;
//   - upstream failures degrade to a `failed` audit record without breaking
//     the control-plane action;
//   - a server with no active channels records a skipped revocation.

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import { registerServerRoutes } from '../src/routes/servers.js';
import { createLiveKitAdmin } from '../src/livekit_admin.js';
import { liveKitRoomName } from '../src/auth/livekit.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';
import { uuidv7 } from '../src/auth/tokens.js';

const T0 = '2026-12-25T08:00:00.000Z';
const API_KEY = 'lk_test_key';
const API_SECRET = 'test-secret-that-is-long-enough-0123456789';
const ENV = { LIVEKIT_API_KEY: API_KEY, LIVEKIT_API_SECRET: API_SECRET };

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

function jsonResponse(value) {
  return new Response(JSON.stringify(value), {
    status: 200,
    headers: { 'Content-Type': 'application/json' },
  });
}

function setup({ rejectFetch = false } = {}) {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const calls = [];
  const fetch = async (url, init) => {
    calls.push({ url: String(url), body: init?.body ? JSON.parse(init.body) : {} });
    if (rejectFetch) throw new Error('network down');
    return jsonResponse({});
  };
  const livekitAdmin = createLiveKitAdmin({ fetch });
  const app = createApp({ db, now: clock.now, registerRoutes: registerServerRoutes, livekitAdmin });
  return { db, clock, app, calls };
}

async function seedOwnerServer(ctx) {
  const ownerId = await seedAccount(ctx.db);
  const ownerSession = await seedSession(ctx.db, ownerId);
  const res = await makeRequest(ctx.app, 'POST', '/v1/servers', {
    token: ownerSession.token,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { name: 'Voice Server', description: 'Self-hosted LiveKit', region: 'ap-east' },
  });
  assert.equal(res.status, 201, `server creation failed: ${res.status}`);
  const created = await readJson(res);
  return { ownerId, ownerToken: ownerSession.token, serverId: created.server.serverId };
}

async function seedMember(ctx, serverId, { role = 'member' } = {}) {
  const accountId = await seedAccount(ctx.db);
  const session = await seedSession(ctx.db, accountId);
  await ctx.db
    .prepare(
      `INSERT INTO server_memberships (id, server_id, account_id, role, status, nickname, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'active', NULL, ?, ?)`,
    )
    .bind(uuidv7(), serverId, accountId, role, T0, T0)
    .run();
  return { accountId, token: session.token };
}

async function seedChannel(ctx, serverId, { status = 'active', name = 'general' } = {}) {
  const channelId = uuidv7();
  await ctx.db
    .prepare(
      `INSERT INTO channels (id, server_id, name, visibility, status, created_at, updated_at)
       VALUES (?, ?, ?, 'public', ?, ?, ?)`,
    )
    .bind(channelId, serverId, name, status, T0, T0)
    .run();
  return channelId;
}

async function auditRow(ctx, action) {
  const row = await ctx.db
    .prepare('SELECT details_json FROM audit_logs WHERE action = ? ORDER BY occurred_at DESC LIMIT 1')
    .bind(action)
    .first();
  return row ? JSON.parse(row.details_json) : null;
}

test('kick calls RemoveParticipant per active channel and keeps the 204 response', async () => {
  const ctx = setup();
  const { ownerToken, serverId } = await seedOwnerServer(ctx);
  const member = await seedMember(ctx, serverId);
  const channelId = await seedChannel(ctx, serverId);
  const room = liveKitRoomName(serverId, channelId);

  const res = await makeRequest(ctx.app, 'DELETE', `/v1/servers/${serverId}/members/${member.accountId}`, {
    token: ownerToken,
    env: ENV,
  });
  assert.equal(res.status, 204);

  const removes = ctx.calls.filter((c) => c.url.endsWith('RemoveParticipant'));
  assert.equal(removes.length, 1);
  assert.equal(removes[0].body.identity, member.accountId);
  assert.equal(removes[0].body.room, room);
  assert.ok(!ctx.calls.some((c) => c.url.endsWith('ListRooms')));

  const details = await auditRow(ctx, 'server.member_kick');
  assert.equal(details.mediaRevocation, 'applied');
  assert.ok(typeof details.mediaRevocationReason === 'string');
});

test('ban calls RemoveParticipant and preserves the moderation response shape', async () => {
  const ctx = setup();
  const { ownerToken, serverId } = await seedOwnerServer(ctx);
  const member = await seedMember(ctx, serverId);
  const channelId = await seedChannel(ctx, serverId);
  const room = liveKitRoomName(serverId, channelId);

  const res = await makeRequest(ctx.app, 'POST', `/v1/servers/${serverId}/bans`, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: member.accountId, reason: 'spam' },
    env: ENV,
  });
  assert.equal(res.status, 201);
  const body = await readJson(res);
  assert.deepEqual(Object.keys(body).sort(), MODERATION_KEYS);
  assert.equal(body.action, 'ban');
  assert.equal(body.userId, member.accountId);

  const removes = ctx.calls.filter((c) => c.url.endsWith('RemoveParticipant'));
  assert.equal(removes.length, 1);
  assert.equal(removes[0].body.identity, member.accountId);
  assert.equal(removes[0].body.room, room);

  const details = await auditRow(ctx, 'server.ban');
  assert.equal(details.mediaRevocation, 'applied');
});

test('mute calls UpdateParticipant with canPublish:false and preserves the response shape', async () => {
  const ctx = setup();
  const { ownerToken, serverId } = await seedOwnerServer(ctx);
  const member = await seedMember(ctx, serverId);
  const channelId = await seedChannel(ctx, serverId);
  const room = liveKitRoomName(serverId, channelId);

  const res = await makeRequest(ctx.app, 'POST', `/v1/servers/${serverId}/mutes`, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: member.accountId, reason: 'loud' },
    env: ENV,
  });
  assert.equal(res.status, 201);
  const body = await readJson(res);
  assert.deepEqual(Object.keys(body).sort(), MODERATION_KEYS);
  assert.equal(body.action, 'mute');

  const updates = ctx.calls.filter((c) => c.url.endsWith('UpdateParticipant'));
  assert.equal(updates.length, 1);
  assert.equal(updates[0].body.identity, member.accountId);
  assert.equal(updates[0].body.room, room);
  assert.deepEqual(updates[0].body.permission, {
    canPublish: false,
    canSubscribe: true,
    canPublishData: false,
    hidden: false,
    recorder: false,
  });

  const details = await auditRow(ctx, 'server.mute');
  assert.equal(details.mediaRevocation, 'applied');
});

test('unmute calls UpdateParticipant with canPublish:true and keeps the 204 response', async () => {
  const ctx = setup();
  const { ownerToken, serverId } = await seedOwnerServer(ctx);
  const member = await seedMember(ctx, serverId);
  const channelId = await seedChannel(ctx, serverId);
  const room = liveKitRoomName(serverId, channelId);

  // Create the mute first, then revoke it.
  const muteRes = await makeRequest(ctx.app, 'POST', `/v1/servers/${serverId}/mutes`, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: member.accountId },
    env: ENV,
  });
  assert.equal(muteRes.status, 201);

  const res = await makeRequest(ctx.app, 'DELETE', `/v1/servers/${serverId}/mutes/${member.accountId}`, {
    token: ownerToken,
    env: ENV,
  });
  assert.equal(res.status, 204);

  const updates = ctx.calls.filter((c) => c.url.endsWith('UpdateParticipant'));
  // Last update is the unmute grant.
  const unmute = updates[updates.length - 1];
  assert.equal(unmute.body.identity, member.accountId);
  assert.equal(unmute.body.room, room);
  assert.equal(unmute.body.permission.canPublish, true);

  const details = await auditRow(ctx, 'server.unmute');
  assert.equal(details.mediaRevocation, 'applied');
});

test('archived channels are not revoked; no active channels records a skipped revocation', async () => {
  const ctx = setup();
  const { ownerToken, serverId } = await seedOwnerServer(ctx);
  const member = await seedMember(ctx, serverId);
  await seedChannel(ctx, serverId, { status: 'archived', name: 'old' });

  const res = await makeRequest(ctx.app, 'DELETE', `/v1/servers/${serverId}/members/${member.accountId}`, {
    token: ownerToken,
    env: ENV,
  });
  assert.equal(res.status, 204);
  assert.equal(ctx.calls.length, 0);

  const details = await auditRow(ctx, 'server.member_kick');
  assert.equal(details.mediaRevocation, 'skipped');
  assert.equal(details.mediaRevocationReason, 'no_active_channels');
});

test('media revocation failures degrade to failed audit records without breaking the action', async () => {
  const ctx = setup({ rejectFetch: true });
  const { ownerToken, serverId } = await seedOwnerServer(ctx);
  const member = await seedMember(ctx, serverId);
  await seedChannel(ctx, serverId);

  const kickRes = await makeRequest(ctx.app, 'DELETE', `/v1/servers/${serverId}/members/${member.accountId}`, {
    token: ownerToken,
    env: ENV,
  });
  assert.equal(kickRes.status, 204);

  const banRes = await makeRequest(ctx.app, 'POST', `/v1/servers/${serverId}/bans`, {
    token: ownerToken,
    headers: { 'Idempotency-Key': uuidv7() },
    body: { userId: member.accountId },
    env: ENV,
  });
  assert.equal(banRes.status, 201);
  const banBody = await readJson(banRes);
  assert.deepEqual(Object.keys(banBody).sort(), MODERATION_KEYS);

  const kickDetails = await auditRow(ctx, 'server.member_kick');
  assert.equal(kickDetails.mediaRevocation, 'failed');
  const banDetails = await auditRow(ctx, 'server.ban');
  assert.equal(banDetails.mediaRevocation, 'failed');
});
