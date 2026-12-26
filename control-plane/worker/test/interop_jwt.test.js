// Interop JWT (HS256, spec 2.3.1): sign/verify round-trip, signature/issuer/expiry checks.

import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';

import {
  signInteropToken,
  verifyInteropToken,
  INTEROP_ISSUER,
} from '../src/auth/interop_jwt.js';

const SECRET = 'fW89sclUJHsXi8iN6mcwsJANo9umr19PDNrX2B_lJQM';

function signWith(payload) {
  return crypto.createHmac('sha256', SECRET).update(payload).digest('base64url');
}

test('sign/verify round-trip preserves claims and 30-day expiry', async () => {
  const now = new Date('2026-12-25T08:00:00.000Z');
  const { token, expiresAt, ttlSeconds } = await signInteropToken({
    subject: 'acc-1',
    role: 'user',
    name: 'Alice',
    epoch: 3,
    ttlSeconds: 30 * 24 * 3600,
    now,
    secret: SECRET,
  });

  const claims = await verifyInteropToken(token, SECRET, { now });
  assert.equal(claims.sub, 'acc-1');
  assert.equal(claims.role, 'user');
  assert.equal(claims.name, 'Alice');
  assert.equal(claims.ep, 3);
  assert.equal(claims.iss, INTEROP_ISSUER);
  assert.equal(ttlSeconds, 30 * 24 * 3600);
  assert.ok(expiresAt.endsWith('Z'));
});

test('rejects tampered signature and wrong secret', async () => {
  const { token } = await signInteropToken({ subject: 'acc-1', secret: SECRET, now: new Date() });
  const [head, payload, sig] = token.split('.');
  const tampered = `${head}.${payload}.${signWith('tampered')}`;
  await assert.rejects(() => verifyInteropToken(tampered, SECRET), /signature/i);
  await assert.rejects(() => verifyInteropToken(token, 'a'.repeat(32)), /signature/i);
});

test('rejects expired token and foreign issuer', async () => {
  const now = new Date('2026-12-25T08:00:00.000Z');
  const { token } = await signInteropToken({
    subject: 'acc-1',
    ttlSeconds: 60,
    now,
    secret: SECRET,
  });
  const later = new Date(now.getTime() + 120_000);
  await assert.rejects(() => verifyInteropToken(token, SECRET, { now: later }), /expired/i);

  // 手动构造一个 iss 不符的令牌。
  const header = Buffer.from(JSON.stringify({ alg: 'HS256', typ: 'JWT' })).toString('base64url');
  const payload = Buffer.from(JSON.stringify({ iss: 'other', sub: 'x', exp: 4_000_000_000 })).toString('base64url');
  const foreign = `${header}.${payload}.${signWith(`${header}.${payload}`)}`;
  await assert.rejects(() => verifyInteropToken(foreign, SECRET), /issuer/i);
});
