// 镜像对账（data scheme B）：定时从站点权威源拉快照，按 id + updated_at upsert 到镜像 D1；
// 再把镜像侧本地新建账号（游客）回写站点 `/api/internal/sync/apply`。
//
// HMAC 契约（站点实测）：
//   - 头 `X-ZF-Timestamp`（毫秒）、`X-ZF-Signature`（hex）；
//   - GET 空 body 签名原文 `${ts}\n""` 之外的空串：`${ts}\n`；POST body 签名原文 `${ts}\n<body>`；
//   - 密钥 `VOICE_SYNC_SECRET`；站点基址 `VOICE_SYNC_SITE_BASE`（默认 www 域名）。

import { run } from '../db/d1.js';
import { uuidv7 } from '../auth/tokens.js';

export const DEFAULT_SITE_BASE = 'https://www.zfsnnb.dpdns.org';

function hexBuffer(bytes) {
  return Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, '0')).join('');
}

async function hmacHex(secret, text) {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    'raw',
    encoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const digest = await crypto.subtle.sign('HMAC', key, encoder.encode(text));
  return hexBuffer(digest);
}

function siteBase(env) {
  const base = typeof env?.VOICE_SYNC_SITE_BASE === 'string' && env.VOICE_SYNC_SITE_BASE.trim()
    ? env.VOICE_SYNC_SITE_BASE.trim().replace(/\/+$/, '')
    : DEFAULT_SITE_BASE;
  return base;
}

/** 为出站请求生成签名头。 */
export async function signedHeaders(secret, timestampMs, bodyString) {
  const signature = await hmacHex(secret, `${timestampMs}\n${bodyString ?? ''}`);
  return {
    'X-ZF-Timestamp': String(timestampMs),
    'X-ZF-Signature': signature,
    'Content-Type': 'application/json',
  };
}

/**
 * 拉取站点快照。
 * @returns {Promise<{cursor: string, records: Array<{entity: string, id: string, record: object}>}>}
 */
export async function fetchSnapshot(env, { fetchImpl = fetch, nowMs = Date.now(), cursor = '' } = {}) {
  const secret = typeof env?.VOICE_SYNC_SECRET === 'string' ? env.VOICE_SYNC_SECRET.trim() : '';
  if (secret.length < 16) throw new Error('VOICE_SYNC_SECRET is not configured');

  const query = cursor ? `?since=${encodeURIComponent(cursor)}` : '';
  const url = `${siteBase(env)}/api/internal/sync/snapshot${query}`;
  const headers = await signedHeaders(secret, nowMs, '');
  const response = await fetchImpl(url, { method: 'GET', headers });
  if (!response.ok) throw new Error(`snapshot_fetch_failed:${response.status}`);
  const payload = await response.json();
  if (!payload || payload.ok !== true) throw new Error('snapshot_rejected');
  return {
    cursor: typeof payload.cursor === 'string' ? payload.cursor : '',
    records: Array.isArray(payload.records) ? payload.records : [],
  };
}

/** 站点 ms 时间戳 → ISO（缺失/非法回落到 nowText）。 */
function msToIso(value, fallback) {
  const ms = Number(value);
  if (!Number.isFinite(ms) || ms <= 0) return fallback;
  return new Date(ms).toISOString();
}

/** 镜像账号 ID 必须为 UUIDv7（D1 表 CHECK 约束）；站点遗留 32 位 hex ID 跳过。 */
const UUIDV7_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

/** 把单条快照记录 upsert 到镜像。当前 Wave 1 落地 voice_users；其余实体记录后跳过。 */
export async function applyRecord(db, record, nowText) {
  const entity = record?.entity;
  const id = record?.id;
  const row = record?.record ?? {};
  if (entity !== 'voice_users') return { applied: false, entity };

  if (typeof id !== 'string' || id === '') throw new Error('voice_users record missing id');
  // 站点遗留账号使用 32 位 hex ID，不符合镜像 D1 的 UUIDv7 主键约束，跳过不入库。
  if (!UUIDV7_RE.test(id)) return { applied: false, entity, reason: 'id_format' };
  const username = typeof row.username === 'string' ? row.username : id;
  const displayName = typeof row.display_name === 'string' ? row.display_name : username;
  // 镜像 avatar_url 列只允许 https:// 或 NULL；相对路径头像回落 NULL。
  const rawAvatar = typeof row.avatar_ref === 'string' ? row.avatar_ref : row.avatar_url ?? null;
  const avatarUrl = typeof rawAvatar === 'string' && /^https:\/\//.test(rawAvatar) ? rawAvatar : null;
  const status = typeof row.status === 'string' ? row.status : 'active';
  const epoch = Number.isInteger(Number(row.token_epoch)) ? Number(row.token_epoch) : 0;
  const isGuest = row.role === 'guest' ? 1 : 0;
  const createdAt = msToIso(row.created_at, nowText);
  const updatedAt = msToIso(record?.updated_at, nowText);

  await run(
    db,
    `INSERT INTO accounts
       (id, username, email, display_name, avatar_url, password_hash, status, platform_role,
        token_epoch, is_guest, pushed_to_site, created_at, updated_at, bio, status_message, profile_version)
     VALUES (?, ?, NULL, ?, ?, NULL, ?, 'user', ?, ?, 1, ?, ?, '', '', 1)
     ON CONFLICT(id) DO UPDATE SET
       username = excluded.username,
       display_name = excluded.display_name,
       avatar_url = excluded.avatar_url,
       status = excluded.status,
       token_epoch = excluded.token_epoch,
       is_guest = excluded.is_guest,
       created_at = excluded.created_at,
       updated_at = excluded.updated_at
     WHERE excluded.updated_at >= accounts.updated_at`,
    id,
    username,
    displayName,
    avatarUrl,
    status,
    epoch,
    isGuest,
    createdAt,
    updatedAt,
  );
  return { applied: true, entity };
}

/** 回写镜像本地新建账号到站点，成功后置 pushed_to_site=1。 */
export async function pushLocalAccounts(db, env, { fetchImpl = fetch, nowMs = Date.now(), log = console } = {}) {
  const secret = typeof env?.VOICE_SYNC_SECRET === 'string' ? env.VOICE_SYNC_SECRET.trim() : '';
  if (secret.length < 16) throw new Error('VOICE_SYNC_SECRET is not configured');

  const pending = await db
    .prepare(
      `SELECT id, username, display_name, avatar_url, status, token_epoch, is_guest, created_at, updated_at
         FROM accounts WHERE pushed_to_site = 0 ORDER BY created_at ASC`,
    )
    .all();
  const rows = pending?.results ?? [];
  const results = { pushed: 0, failed: 0 };

  for (const row of rows) {
    const record = {
      id: row.id,
      username: row.username,
      display_name: row.display_name,
      avatar_ref: row.avatar_url,
      avatar_color: '#ff2d4a',
      role: row.is_guest ? 'guest' : 'user',
      status: row.status,
      created_at: row.created_at,
      last_login_at: null,
      token_epoch: row.token_epoch,
    };
    const event = {
      eventId: uuidv7(),
      type: 'upsert',
      entity: 'voice_users',
      id: row.id,
      record,
      updated_at: Date.parse(row.updated_at) || nowMs,
      at: nowMs,
    };
    const bodyString = JSON.stringify({ events: [event] });
    const headers = await signedHeaders(secret, nowMs, bodyString);
    const url = `${siteBase(env)}/api/internal/sync/apply`;
    try {
      const response = await fetchImpl(url, { method: 'POST', headers, body: bodyString });
      if (!response.ok) throw new Error(`apply_failed:${response.status}`);
      await run(db, 'UPDATE accounts SET pushed_to_site = 1 WHERE id = ?', row.id);
      results.pushed += 1;
    } catch (error) {
      results.failed += 1;
      log.error(
        JSON.stringify({
          level: 'error',
          event: 'reconcile_apply_failed',
          accountId: row.id,
          name: error?.name ?? 'Error',
        }),
      );
    }
  }
  return results;
}

/** 一轮对账：拉快照 upsert → 回写本地新账号。 */
export async function reconcileOnce(env, { db, fetchImpl = fetch, now = new Date(), log = console } = {}) {
  if (!db) throw new Error('db not configured');
  const nowText = now.toISOString();
  const snapshot = await fetchSnapshot(env, { fetchImpl, nowMs: now.getTime() });
  let applied = 0;
  let skipped = 0;
  for (const record of snapshot.records) {
    try {
      const result = await applyRecord(db, record, nowText);
      if (result.applied) applied += 1;
      else skipped += 1;
    } catch (error) {
      skipped += 1;
      log.error(
        JSON.stringify({
          level: 'error',
          event: 'reconcile_apply_skipped',
          entity: record?.entity ?? null,
          id: record?.id ?? null,
          name: error?.name ?? 'Error',
          message: error?.message ?? null,
        }),
      );
    }
  }
  const push = await pushLocalAccounts(db, env, { fetchImpl, nowMs: now.getTime(), log });
  return { cursor: snapshot.cursor, records: snapshot.records.length, applied, skipped, ...push };
}
