// Wave 1: 互信 JWT 签发（guest/register/login）与 /v1/auth/me 本地验签 + ep 比对。

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import { registerAccountRoutes } from '../src/routes/accounts.js';
import { verifyInteropToken, signInteropToken } from '../src/auth/interop_jwt.js';
import { uuidv7 } from '../src/auth/tokens.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock } from './helpers/requests.js';

const SECRET = '0123456789abcdef0123456789abcdef';
const T0 = '2026-12-25T08:00:00.000Z';

function makeApp() {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const app = createApp({
    db,
    now: clock.now,
    registerRoutes: (router, deps) => registerAccountRoutes(router, deps),
  });
  return { app, db, clock, env: { VOICE_TRUST_SECRET: SECRET } };
}

test('POST /v1/auth/guest 签发 role=guest 互信 JWT，/me 验签通过', async () => {
  const { app, env } = makeApp();
  const response = await makeRequest(app, 'POST', '/v1/auth/guest', { env });
  assert.equal(response.status, 201);
  const body = await readJson(response);
  assert.ok(body.user.userId);
  assert.equal(typeof body.token, 'string');
  assert.equal(body.token.split('.').length, 3);
  // 旧 session 字段不下发给游客
  assert.equal(body.session, undefined);
  assert.equal(body.sessionToken, undefined);

  const payload = await verifyInteropToken(body.token, SECRET, { now: new Date(T0) });
  assert.equal(payload.sub, body.user.userId);
  assert.equal(payload.role, 'guest');
  assert.equal(payload.ep, 0);
  assert.equal(payload.iss, 'zfvoice');

  const me = await makeRequest(app, 'GET', '/v1/auth/me', { token: body.token, env });
  assert.equal(me.status, 200);
  const meBody = await readJson(me);
  assert.equal(meBody.userId, body.user.userId);
});

test('注册/登录返回的互信 JWT role=user，ep 与 token_epoch 一致', async () => {
  const { app, env } = makeApp();
  const reg = await makeRequest(app, 'POST', '/v1/auth/register', {
    body: { username: 'alice_01', displayName: 'Alice', password: 'correct-horse-battery' },
    headers: { 'Idempotency-Key': uuidv7() },
    env,
  });
  assert.equal(reg.status, 201);
  const regBody = await readJson(reg);
  const regPayload = await verifyInteropToken(regBody.token, SECRET, { now: new Date(T0) });
  assert.equal(regPayload.role, 'user');
  assert.equal(regPayload.ep, 0);
  assert.equal(regPayload.sub, regBody.user.userId);

  const login = await makeRequest(app, 'POST', '/v1/auth/login', {
    body: { username: 'alice_01', password: 'correct-horse-battery' },
    headers: { 'Idempotency-Key': uuidv7() },
    env,
  });
  assert.equal(login.status, 200);
  const loginBody = await readJson(login);
  const loginPayload = await verifyInteropToken(loginBody.token, SECRET, { now: new Date(T0) });
  assert.equal(loginPayload.sub, regBody.user.userId);
});

test('/me：ep 不匹配 401；伪造签名 401；无 token 落到旧 session 路径', async () => {
  const { app, env } = makeApp();
  const guest = await makeRequest(app, 'POST', '/v1/auth/guest', { env });
  const guestBody = await readJson(guest);

  // 同主体但 epoch=1（改密/封禁后的旧令牌）：ep 比对失败。
  const stale = await signInteropToken({
    subject: guestBody.user.userId,
    role: 'guest',
    epoch: 1,
    secret: SECRET,
  });
  const staleMe = await makeRequest(app, 'GET', '/v1/auth/me', { token: stale.token, env });
  assert.equal(staleMe.status, 401);

  const bad = await makeRequest(app, 'GET', '/v1/auth/me', { token: 'a.b.c', env });
  assert.equal(bad.status, 401);

  // 无 Authorization：旧 session 路径在缺 session 时返回 401。
  const anon = await makeRequest(app, 'GET', '/v1/auth/me', { env });
  assert.equal(anon.status, 401);
});
