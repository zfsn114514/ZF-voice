// Mirror sync endpoint HMAC verification (spec 2.2.3 / site实测契约).
// Missing/expired/bad signatures are 403 and never echo the expected signature.

import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';

import { createApp } from '../src/app.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson } from './helpers/requests.js';

const SYNC_SECRET = 'EmWUcYAh2hz_ZOyP3fMd-hR5I72Jh852MjUBcPK0ZoM';
const ENV = { VOICE_SYNC_SECRET: SYNC_SECRET };

function sign(ts, rawBody) {
  return crypto.createHmac('sha256', SYNC_SECRET).update(`${ts}\n${rawBody}`).digest('hex');
}

function signedApp() {
  return createApp({ db: createMemoryD1(), env: ENV });
}

test('valid event is accepted and idempotent on replay', async () => {
  const app = signedApp();
  const event = {
    eventId: 'evt-1',
    entity: 'voice_users',
    id: 'acc-1',
    record: { id: 'acc-1', username: 'alice' },
  };
  const raw = JSON.stringify(event);
  const ts = Date.now();
  const sig = sign(ts, raw);

  const first = await makeRequest(app, 'POST', '/internal/sync/event', {
    rawBody: raw,
    headers: { 'X-ZF-Timestamp': String(ts), 'X-ZF-Signature': sig },
    env: ENV,
  });
  assert.equal(first.status, 200);
  const firstBody = await readJson(first);
  assert.equal(firstBody.ok, true);
  assert.equal(firstBody.applied, true);

  // 重复投递：同 eventId 幂等，不重复应用。
  const replay = await makeRequest(app, 'POST', '/internal/sync/event', {
    rawBody: raw,
    headers: { 'X-ZF-Timestamp': String(ts), 'X-ZF-Signature': sig },
    env: ENV,
  });
  assert.equal(replay.status, 200);
  assert.equal((await readJson(replay)).applied, false);
});

test('missing signature returns 403', async () => {
  const app = signedApp();
  const event = { eventId: 'evt-2', entity: 'channels', id: 'ch-1', record: {} };
  const res = await makeRequest(app, 'POST', '/internal/sync/event', {
    body: event,
    env: ENV,
  });
  assert.equal(res.status, 403);
});

test('bad signature returns 403 without echoing expected value', async () => {
  const app = signedApp();
  const event = { eventId: 'evt-3', entity: 'channels', id: 'ch-1', record: {} };
  const raw = JSON.stringify(event);
  const ts = Date.now();
  const res = await makeRequest(app, 'POST', '/internal/sync/event', {
    rawBody: raw,
    headers: { 'X-ZF-Timestamp': String(ts), 'X-ZF-Signature': '0'.repeat(64) },
    env: ENV,
  });
  assert.equal(res.status, 403);
  const body = await readJson(res);
  assert.equal(JSON.stringify(body).includes('0'.repeat(64)), false);
});

test('stale timestamp outside ±5 minute window returns 403', async () => {
  const app = signedApp();
  const event = { eventId: 'evt-4', entity: 'channels', id: 'ch-1', record: {} };
  const raw = JSON.stringify(event);
  const stale = Date.now() - 6 * 60 * 1000;
  const sig = sign(stale, raw);
  const res = await makeRequest(app, 'POST', '/internal/sync/event', {
    rawBody: raw,
    headers: { 'X-ZF-Timestamp': String(stale), 'X-ZF-Signature': sig },
    env: ENV,
  });
  assert.equal(res.status, 403);
});
