// Unit tests for the channel-driven LiveKit admin revocation client (no real
// network). Covers: wss→https base derivation, admin JWT payload/HS256 signature,
// per-room RemoveParticipant / UpdateParticipant request bodies, multi-room
// iteration, 404 benign handling, empty-channel skip, and degradation paths.

import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';

import {
  createLiveKitAdmin,
  httpBaseFromWss,
  signAdminToken,
  REVOCATION_STATUS,
} from '../src/livekit_admin.js';

const API_KEY = 'lk_test_key';
const API_SECRET = 'test-secret-that-is-long-enough-0123456789';
const CREDENTIALS = { LIVEKIT_API_KEY: API_KEY, LIVEKIT_API_SECRET: API_SECRET };

const SERVER_ID = '019a0000-0000-7000-8000-000000000001';
const CHANNEL_A = '019a0000-0000-7000-8000-000000000002';
const CHANNEL_B = '019a0000-0000-7000-8000-000000000003';
const ROOM_A = `srv-${SERVER_ID}-chn-${CHANNEL_A}`;
const ROOM_B = `srv-${SERVER_ID}-chn-${CHANNEL_B}`;

function decodeJwtPart(part) {
  return JSON.parse(Buffer.from(part, 'base64url').toString('utf8'));
}

function bearerRoom(headers) {
  const token = String(headers.Authorization ?? '').replace(/^Bearer /, '');
  const [, payloadPart] = token.split('.');
  return decodeJwtPart(payloadPart).video.room;
}

/** Records RPC calls; `respond` may map a room/body to a status or payload. */
function mockFetch(respond) {
  const calls = [];
  const fetch = async (url, init) => {
    const body = init?.body ? JSON.parse(init.body) : {};
    const headers = init?.headers ?? {};
    calls.push({ url: String(url), body, headers });
    const outcome = respond ? respond(calls[calls.length - 1]) : {};
    const status = outcome.status ?? 200;
    return new Response(JSON.stringify(outcome.body ?? {}), {
      status,
      headers: { 'Content-Type': 'application/json' },
    });
  };
  return { fetch, calls };
}

test('httpBaseFromWss derives the HTTPS base and rejects invalid input', () => {
  assert.equal(httpBaseFromWss('wss://voice.zfsnnb.dpdns.org'), 'https://voice.zfsnnb.dpdns.org');
  assert.equal(httpBaseFromWss('wss://voice.example.com/'), 'https://voice.example.com');
  assert.equal(httpBaseFromWss('ws://voice.example.com:7880'), 'http://voice.example.com:7880');
  assert.equal(httpBaseFromWss('wss://voice.example.com/path/'), 'https://voice.example.com');
  assert.equal(httpBaseFromWss(''), null);
  assert.equal(httpBaseFromWss('not-a-url'), null);
  assert.equal(httpBaseFromWss(null), null);
});

test('signAdminToken issues a verifiable HS256 JWT with roomAdmin grant and 60s TTL', async () => {
  const now = new Date('2026-12-25T08:00:00.000Z');
  const token = await signAdminToken({ apiKey: API_KEY, apiSecret: API_SECRET, roomName: ROOM_A, now });
  const [headerPart, payloadPart, signaturePart] = token.split('.');
  assert.deepEqual(decodeJwtPart(headerPart), { alg: 'HS256', typ: 'JWT' });

  const payload = decodeJwtPart(payloadPart);
  assert.equal(payload.iss, API_KEY);
  assert.equal(payload.sub, 'zfvoice-control-plane');
  assert.equal(payload.nbf, Math.floor(now.getTime() / 1000));
  assert.equal(payload.exp - payload.nbf, 60);
  assert.deepEqual(payload.video, { roomAdmin: true, room: ROOM_A, roomJoin: true });

  const expected = createHmac('sha256', API_SECRET)
    .update(`${headerPart}.${payloadPart}`)
    .digest('base64url');
  assert.equal(signaturePart, expected);
});

test('kick calls RemoveParticipant once per channel room with a per-room admin token', async () => {
  const { fetch, calls } = mockFetch();
  const admin = createLiveKitAdmin({ fetch });

  const result = await admin.kick({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [ROOM_A, ROOM_B],
    identity: 'user-1',
  });

  assert.equal(result.status, REVOCATION_STATUS.APPLIED);
  assert.equal(result.rooms, 2);
  const removes = calls.filter((c) => c.url.endsWith('RemoveParticipant'));
  assert.equal(removes.length, 2);
  assert.ok(!calls.some((c) => c.url.endsWith('ListRooms')));

  const byRoom = Object.fromEntries(removes.map((c) => [c.body.room, c]));
  assert.equal(byRoom[ROOM_A].body.identity, 'user-1');
  assert.equal(byRoom[ROOM_B].body.identity, 'user-1');
  assert.equal(bearerRoom(byRoom[ROOM_A].headers), ROOM_A);
  assert.equal(bearerRoom(byRoom[ROOM_B].headers), ROOM_B);
  assert.match(removes[0].headers.Authorization, /^Bearer /);
});

test('setPublishPermission mutes with canPublish:false and unmutes with canPublish:true', async () => {
  const { fetch, calls } = mockFetch();
  const admin = createLiveKitAdmin({ fetch });

  const muted = await admin.setPublishPermission({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [ROOM_A],
    identity: 'user-1',
    canPublish: false,
  });
  assert.equal(muted.status, REVOCATION_STATUS.APPLIED);
  assert.equal(muted.reason, 'permission_updated');
  const muteUpdate = calls.find((c) => c.url.endsWith('UpdateParticipant'));
  assert.equal(muteUpdate.body.room, ROOM_A);
  assert.equal(muteUpdate.body.identity, 'user-1');
  assert.deepEqual(muteUpdate.body.permission, {
    canPublish: false,
    canSubscribe: true,
    canPublishData: false,
    hidden: false,
    recorder: false,
  });

  const unmuted = await admin.setPublishPermission({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [ROOM_A],
    identity: 'user-1',
    canPublish: true,
  });
  assert.equal(unmuted.status, REVOCATION_STATUS.APPLIED);
  const unmuteUpdate = [...calls].reverse().find((c) => c.url.endsWith('UpdateParticipant'));
  assert.equal(unmuteUpdate.body.permission.canPublish, true);
});

test('404 on one room is benign; the other room still yields an applied result', async () => {
  const { fetch, calls } = mockFetch((call) =>
    call.body.room === ROOM_A ? { status: 404, body: {} } : {},
  );
  const admin = createLiveKitAdmin({ fetch });

  const kick = await admin.kick({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [ROOM_A, ROOM_B],
    identity: 'user-1',
  });
  assert.equal(kick.status, REVOCATION_STATUS.APPLIED);
  assert.equal(kick.rooms, 2);
  assert.equal(calls.filter((c) => c.url.endsWith('RemoveParticipant')).length, 2);

  const mute = await admin.setPublishPermission({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [ROOM_A],
    identity: 'user-1',
    canPublish: false,
  });
  assert.equal(mute.status, REVOCATION_STATUS.APPLIED);
  assert.equal(mute.reason, 'permission_updated');
});

test('empty active channel list skips the media revocation', async () => {
  const { fetch, calls } = mockFetch();
  const admin = createLiveKitAdmin({ fetch });

  const kick = await admin.kick({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [],
    identity: 'user-1',
  });
  assert.equal(kick.status, REVOCATION_STATUS.SKIPPED);
  assert.equal(kick.reason, 'no_active_channels');
  assert.equal(calls.length, 0);

  const mute = await admin.setPublishPermission({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [],
    identity: 'user-1',
    canPublish: false,
  });
  assert.equal(mute.status, REVOCATION_STATUS.SKIPPED);
  assert.equal(mute.reason, 'no_active_channels');
});

test('non-404 upstream failure on one room degrades to partial_failure', async () => {
  const { fetch } = mockFetch((call) =>
    call.body.room === ROOM_A ? { status: 500, body: {} } : {},
  );
  const admin = createLiveKitAdmin({ fetch });
  const result = await admin.kick({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [ROOM_A, ROOM_B],
    identity: 'user-1',
  });
  assert.equal(result.status, REVOCATION_STATUS.FAILED);
  assert.equal(result.reason, 'http_500');
  assert.equal(result.failed, 1);
});

test('aborted / timed-out requests degrade to failed with a timeout reason', async () => {
  const fetch = async () => {
    const error = new Error('The operation was aborted');
    error.name = 'AbortError';
    throw error;
  };
  const admin = createLiveKitAdmin({ fetch });
  const result = await admin.kick({
    env: CREDENTIALS,
    livekitUrl: 'wss://voice.example.com',
    rooms: [ROOM_A],
    identity: 'user-1',
  });
  assert.equal(result.status, REVOCATION_STATUS.FAILED);
  assert.equal(result.reason, 'timeout');
});

test('missing signing credentials skip the media revocation', async () => {
  const { fetch, calls } = mockFetch();
  const admin = createLiveKitAdmin({ fetch });
  const result = await admin.kick({
    env: {},
    livekitUrl: 'wss://voice.example.com',
    rooms: [ROOM_A],
    identity: 'user-1',
  });
  assert.equal(result.status, REVOCATION_STATUS.SKIPPED);
  assert.equal(result.reason, 'credentials_or_endpoint');
  assert.equal(calls.length, 0);
});

test('unconfigured LiveKit endpoint skips the media revocation', async () => {
  const { fetch, calls } = mockFetch();
  const admin = createLiveKitAdmin({ fetch });
  const result = await admin.kick({
    env: CREDENTIALS,
    livekitUrl: null,
    rooms: [ROOM_A],
    identity: 'user-1',
  });
  assert.equal(result.status, REVOCATION_STATUS.SKIPPED);
  assert.equal(result.reason, 'credentials_or_endpoint');
  assert.equal(calls.length, 0);
});
