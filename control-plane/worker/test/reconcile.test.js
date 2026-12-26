// 对账快照落镜像的约束守卫：遗留 32 位 hex ID 跳过；相对路径头像回落 NULL。
import test from 'node:test';
import assert from 'node:assert/strict';

import { createMemoryD1 } from './helpers/memory-d1.js';
import { applyRecord } from '../src/sync/reconcile.js';

const UUID7 = '01a2b32d-826e-718f-863e-a425d396eed1';

function record(id, overrides = {}) {
  return {
    entity: 'voice_users',
    id,
    record: {
      id,
      username: 'synced_1',
      display_name: '同步用户',
      avatar_ref: 'voice/avatars/x.jpg',
      role: 'user',
      status: 'active',
      created_at: '2026-12-26T15:00:00.000Z',
      token_epoch: 0,
      ...overrides,
    },
    updated_at: 1798300000000,
  };
}

test('遗留 32 位 hex ID 不符合镜像 UUIDv7 主键约束，跳过不入库', async () => {
  const db = createMemoryD1();
  const result = await applyRecord(db, record('66e6d651117baa90dacc55703a04ee75'), '2026-12-26T15:00:00.000Z');
  assert.equal(result.applied, false);
  assert.equal(result.reason, 'id_format');
  const rows = await db.prepare('SELECT COUNT(*) AS n FROM accounts').first();
  assert.equal(rows.n, 0);
});

test('相对路径头像回落 NULL，https 头像保留', async () => {
  const db = createMemoryD1();
  await applyRecord(db, record(UUID7), '2026-12-26T15:00:00.000Z');
  const row = (await db.prepare('SELECT avatar_url FROM accounts WHERE id = ?').bind(UUID7).all()).results[0];
  assert.equal(row.avatar_url, null);

  await db.prepare('DELETE FROM accounts WHERE id = ?').bind(UUID7).run();
  await applyRecord(
    db,
    record(UUID7, { avatar_ref: 'https://cdn.example.com/a.jpg' }),
    '2026-12-26T15:00:00.000Z',
  );
  const row2 = (await db.prepare('SELECT avatar_url FROM accounts WHERE id = ?').bind(UUID7).all()).results[0];
  assert.equal(row2.avatar_url, 'https://cdn.example.com/a.jpg');
});

test('UUIDv7 快照记录正常 upsert', async () => {
  const db = createMemoryD1();
  const result = await applyRecord(db, record(UUID7), '2026-12-26T15:00:00.000Z');
  assert.equal(result.applied, true);
  const row = (await db.prepare('SELECT username, is_guest, token_epoch FROM accounts WHERE id = ?').bind(UUID7).all()).results[0];
  assert.equal(row.username, 'synced_1');
  assert.equal(row.is_guest, 0);
  assert.equal(row.token_epoch, 0);
});
