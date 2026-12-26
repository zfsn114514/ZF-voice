// 镜像同步接收端点（spec 2.2.3 / 2.8，站点实测契约）。
//
// 站点写操作后推送 `POST /internal/sync/event`，HMAC-SHA256 校验：
//   - 头 `X-ZF-Timestamp`（毫秒）、`X-ZF-Signature`（hex）；
//   - 签名原文 `${timestamp}\n${body}`，key = VOICE_SYNC_SECRET；
//   - 时间窗 ±5 分钟；GET/空 body 以空字符串参与签名；
//   - 缺失 / 过期 / 错签一律 403，且不回显期望签名。
// 事件按 `eventId` 幂等；落库冲突以 `id + updated_at` 大者胜（由对账流程复核）。

import { ApiError } from '../http/errors.js';
import { readJsonBodyWithRaw } from '../http/validate.js';
import { first, run } from '../db/d1.js';

export const SYNC_WINDOW_MS = 5 * 60 * 1000;

/** 读取同步 HMAC 密钥；缺失抛 `service_unavailable`。 */
export function readSyncSecret(env) {
  const secret = typeof env?.VOICE_SYNC_SECRET === 'string' ? env.VOICE_SYNC_SECRET.trim() : '';
  if (secret.length < 16) {
    throw new ApiError('service_unavailable', 'Sync secret is not configured');
  }
  return secret;
}

function hexBuffer(bytes) {
  return Array.from(new Uint8Array(bytes), (b) => b.toString(16).padStart(2, '0')).join('');
}

function constantTimeEqual(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/**
 * 校验同步请求签名。失败抛 403 `forbidden`（不回显期望签名）。
 *
 * @param {object} options
 * @param {Headers} options.headers
 * @param {string} options.rawBody 原始请求体（GET/空体传 ''）
 * @param {string} options.secret
 * @param {number} [options.nowMs] 当前毫秒时间戳
 * @param {number} [options.windowMs]
 */
export async function verifySyncSignature({ headers, rawBody, secret, nowMs = Date.now(), windowMs = SYNC_WINDOW_MS }) {
  const timestampRaw = headers.get('X-ZF-Timestamp');
  const signature = headers.get('X-ZF-Signature');
  if (timestampRaw === null || signature === null || timestampRaw === '' || signature === '') {
    throw new ApiError('forbidden', 'Missing sync signature');
  }
  const timestamp = Number(timestampRaw);
  if (!Number.isFinite(timestamp) || !Number.isInteger(timestamp)) {
    throw new ApiError('forbidden', 'Invalid sync timestamp');
  }
  if (Math.abs(nowMs - timestamp) > windowMs) {
    throw new ApiError('forbidden', 'Sync timestamp expired');
  }

  const encoder = new TextEncoder();
  const signingInput = `${timestamp}\n${rawBody ?? ''}`;
  const key = await crypto.subtle.importKey(
    'raw',
    encoder.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const digest = await crypto.subtle.sign('HMAC', key, encoder.encode(signingInput));
  const expected = hexBuffer(digest);
  if (!constantTimeEqual(expected, signature.toLowerCase())) {
    throw new ApiError('forbidden', 'Invalid sync signature');
  }
  return { timestamp };
}

export function registerSyncRoutes(router, deps) {
  void deps;

  // POST /internal/sync/event ------------------------------------------------
  router.post('/internal/sync/event', async (ctx) => {
    const secret = readSyncSecret(ctx.env);
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);
    await verifySyncSignature({
      headers: ctx.request.headers,
      rawBody: raw,
      secret,
      nowMs: ctx.now().getTime(),
    });

    const eventId = typeof value.eventId === 'string' ? value.eventId : '';
    const entity = typeof value.entity === 'string' ? value.entity : '';
    const recordId = typeof value.id === 'string' ? value.id : '';
    if (eventId === '' || entity === '' || recordId === '') {
      throw new ApiError('bad_request', 'Sync event requires eventId, entity and id');
    }

    const existing = await first(
      ctx.db,
      'SELECT event_id FROM sync_events WHERE event_id = ?',
      eventId,
    );
    if (existing) {
      // 幂等：重复投递直接返回成功，不重复应用。
      return ctx.json({ ok: true, applied: false, eventId });
    }

    const nowText = ctx.now().toISOString();
    await run(
      ctx.db,
      `INSERT INTO sync_events (event_id, entity, record_id, payload_json, created_at)
       VALUES (?, ?, ?, ?, ?)`,
      eventId,
      entity,
      recordId,
      JSON.stringify(value.record ?? {}),
      nowText,
    );

    // 镜像落库（accounts/channels/channel_settings/servers）由 reconcile 流程按
    // id + updated_at 应用；事件先落幂等表，避免重复事件重复写。
    return ctx.json({ ok: true, applied: true, eventId });
  });
}
