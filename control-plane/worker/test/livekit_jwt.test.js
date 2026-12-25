// Unit tests for the LiveKit JWT signing helper (no network).

import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';

import {
  DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS,
  MAX_LIVEKIT_TOKEN_TTL_SECONDS,
  liveKitRoomName,
  readLiveKitCredentials,
  signLiveKitToken,
} from '../src/auth/livekit.js';

const API_KEY = 'lk_test_key';
const API_SECRET = 'test-secret-that-is-long-enough-0123456789';

function decodeJwtPart(part) {
  return JSON.parse(Buffer.from(part, 'base64url').toString('utf8'));
}

test('signLiveKitToken produces a verifiable HS256 JWT with minimal grants', async () => {
  const now = new Date('2026-12-25T08:00:00.000Z');
  const result = await signLiveKitToken({
    apiKey: API_KEY,
    apiSecret: API_SECRET,
    identity: 'user-1',
    name: 'User One',
    roomName: liveKitRoomName('019a0000-0000-7000-8000-000000000003', '019a0000-0000-7000-8000-000000000004'),
    canPublish: true,
    canSubscribe: true,
    now,
  });

  const parts = result.token.split('.');
  assert.equal(parts.length, 3);
  const [headerPart, payloadPart, signaturePart] = parts;
  assert.deepEqual(decodeJwtPart(headerPart), { alg: 'HS256', typ: 'JWT' });

  const payload = decodeJwtPart(payloadPart);
  assert.equal(payload.iss, API_KEY);
  assert.equal(payload.sub, 'user-1');
  assert.equal(payload.name, 'User One');
  assert.equal(payload.exp - payload.nbf, DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS);
  assert.equal(payload.nbf, Math.floor(now.getTime() / 1000));
  assert.deepEqual(payload.video, {
    roomJoin: true,
    room: 'srv-019a0000-0000-7000-8000-000000000003-chn-019a0000-0000-7000-8000-000000000004',
    canPublish: true,
    canSubscribe: true,
    canPublishData: false,
  });

  const expected = createHmac('sha256', API_SECRET)
    .update(`${headerPart}.${payloadPart}`)
    .digest('base64url');
  assert.equal(signaturePart, expected);
  assert.equal(result.ttlSeconds, DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS);
  assert.equal(result.expiresAt, new Date((payload.nbf + DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS) * 1000).toISOString());
});

test('viewer-only tokens disable publishing', async () => {
  const { token } = await signLiveKitToken({
    apiKey: API_KEY,
    apiSecret: API_SECRET,
    identity: 'viewer-1',
    roomName: 'srv-x-chn-y',
    canPublish: false,
    canSubscribe: true,
    ttlSeconds: 120,
  });
  const payload = decodeJwtPart(token.split('.')[1]);
  assert.equal(payload.video.canPublish, false);
  assert.equal(payload.video.canSubscribe, true);
  assert.equal(payload.exp - payload.nbf, 120);
});

test('signLiveKitToken enforces TTL bounds and required fields', async () => {
  const base = {
    apiKey: API_KEY,
    apiSecret: API_SECRET,
    identity: 'user-1',
    roomName: 'srv-x-chn-y',
    canPublish: false,
    canSubscribe: true,
  };
  await assert.rejects(() => signLiveKitToken({ ...base, ttlSeconds: 0 }), TypeError);
  await assert.rejects(() => signLiveKitToken({ ...base, ttlSeconds: MAX_LIVEKIT_TOKEN_TTL_SECONDS + 1 }), TypeError);
  await assert.rejects(() => signLiveKitToken({ ...base, ttlSeconds: 1.5 }), TypeError);
  await assert.rejects(() => signLiveKitToken({ ...base, identity: '' }), TypeError);
  await assert.rejects(() => signLiveKitToken({ ...base, roomName: '' }), TypeError);
  await assert.rejects(() => signLiveKitToken({ ...base, apiSecret: 'short' }), TypeError);
});

test('readLiveKitCredentials requires env secrets and never leaks them', () => {
  assert.throws(() => readLiveKitCredentials({}), (e) => e.code === 'service_unavailable');
  assert.throws(() => readLiveKitCredentials({ LIVEKIT_API_KEY: 'key' }), (e) => e.code === 'service_unavailable');
  const creds = readLiveKitCredentials({ LIVEKIT_API_KEY: API_KEY, LIVEKIT_API_SECRET: API_SECRET });
  assert.deepEqual(creds, { apiKey: API_KEY, apiSecret: API_SECRET });
});
