// Wave 1: 对账拉取 upsert 与本地新账号回写，HMAC 出站签名校验。

import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';

import { reconcileOnce, signedHeaders } from '../src/sync/reconcile.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { uuidv7 } from '../src/auth/tokens.js';

const SECRET = 'abcdef0123456789abcdef0123456789abcdef01';
const ENV = { VOICE_SYNC_SECRET: SECRET, VOICE_SYNC_SITE_BASE: 'https://www.zfsnnb.dpdns.org' };

function recomputeHex(secret, text) {
  return createHmac('sha256', secret).update(text).digest('hex');
}

function makeFakeFetch(snapshotBody, applyStatus = 200) {
  const calls = [];
  const fetchImpl = async (url, opts = {}) => {
    calls.push({ url, opts });
    if (url.includes('/snapshot')) {
      return { ok: true, status: 200, json: async () => snapshotBody };
    }
    return { ok: applyStatus >= 200 && applyStatus < 300, status: applyStatus, json: async () => ({ ok: true }) };
  };
  return { calls, fetchImpl };
}

test('快照 GET 按空 body 签名，voice_users 按 id+updated_at upsert', async () => {
  const db = createMemoryD1();
  const userId = uuidv7();
  const snapshot = {
    ok: true,
    cursor: '2026-12-25T09:00:00Z',
    records: [
      {
        entity: 'voice_users',
        id: userId,
        record: {
          id: userId,
          username: 'site_alice',
          display_name: 'Alice',
          avatar_ref: null,
          avatar_color: null,
          role: 'user',
          status: 'active',
          token_epoch: 2,
          created_at: '2026-12-25T08:00:00.000Z',
          last_login_at: null,
        },
        updated_at: 1766651400000,
      },
    ],
  };
  const { calls, fetchImpl } = makeFakeFetch(snapshot);
  const summary = await reconcileOnce(ENV, { db, fetchImpl, now: new Date('2026-12-25T09:00:00.000Z') });

  assert.equal(summary.records, 1);
  assert.equal(summary.applied, 1);
  assert.equal(summary.cursor, '2026-12-25T09:00:00Z');

  const getCall = calls[0];
  assert.ok(getCall.url.includes('/api/internal/sync/snapshot'));
  const ts = getCall.opts.headers['X-ZF-Timestamp'];
  const sig = getCall.opts.headers['X-ZF-Signature'];
  assert.equal(recomputeHex(SECRET, `${ts}\n`), sig);

  const row = (await db.prepare('SELECT username, token_epoch, pushed_to_site FROM accounts WHERE id = ?').bind(userId).all()).results[0];
  assert.equal(row.username, 'site_alice');
  assert.equal(row.token_epoch, 2);
  assert.equal(row.pushed_to_site, 1); // 站点来的记录不回写
});

test('本地新建游客账号被回写 apply，成功后置 pushed_to_site=1', async () => {
  const db = createMemoryD1();
  const localId = uuidv7();
  await db
    .prepare(
      `INSERT INTO accounts (id, username, display_name, status, platform_role, token_epoch, is_guest, pushed_to_site, created_at, updated_at)
       VALUES (?, 'guest-local', '访客x', 'active', 'user', 0, 1, 0, '2026-12-25T08:00:00.000Z', '2026-12-25T08:00:00.000Z')`,
    )
    .bind(localId)
    .run();

  const { calls, fetchImpl } = makeFakeFetch({ ok: true, cursor: '', records: [] });
  const summary = await reconcileOnce(ENV, { db, fetchImpl, now: new Date('2026-12-25T09:00:00.000Z') });
  assert.equal(summary.pushed, 1);

  const applyCall = calls.find((c) => c.url.includes('/apply'));
  assert.ok(applyCall);
  const body = JSON.parse(applyCall.opts.body);
  assert.equal(body.events.length, 1);
  const ev = body.events[0];
  assert.equal(ev.entity, 'voice_users');
  assert.equal(ev.id, localId);
  assert.equal(ev.record.role, 'guest');
  assert.equal(ev.record.avatar_ref, null);
  const ts = applyCall.opts.headers['X-ZF-Timestamp'];
  const sig = applyCall.opts.headers['X-ZF-Signature'];
  assert.equal(recomputeHex(SECRET, `${ts}\n${applyCall.opts.body}`), sig);

  const row = (await db.prepare('SELECT pushed_to_site FROM accounts WHERE id = ?').bind(localId).all()).results[0];
  assert.equal(row.pushed_to_site, 1);
});

test('signedHeaders 对 POST body 计算 HMAC-SHA256 hex', async () => {
  const headers = await signedHeaders(SECRET, 1703500000000, '{"a":1}');
  assert.equal(headers['X-ZF-Timestamp'], '1703500000000');
  assert.equal(headers['X-ZF-Signature'], recomputeHex(SECRET, '1703500000000\n{"a":1}'));
});
