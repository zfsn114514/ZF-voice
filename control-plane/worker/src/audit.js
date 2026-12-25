// Append-only audit trail helper (contract §2, C-03 requirements).
// `details` must already be redacted: never include tokens, secrets or file contents.

import { uuidv7 } from './auth/tokens.js';
import { nowIso, run } from './db/d1.js';

const TARGET_TYPES = new Set([
  'account',
  'oauth_identity',
  'session',
  'server',
  'heartbeat',
  'channel',
  'server_membership',
  'channel_member',
  'channel_whitelist',
  'message',
  'attachment',
  'upload_session',
  'live_stream',
  'idempotency_key',
  'enrollment_token',
  'host_token',
  'livestream_request',
  'livestream_report',
]);

const RESULTS = new Set(['success', 'denied', 'error']);

/**
 * Inserts an audit_logs row. Returns the new audit id.
 * @param {object} ctx route context
 * @param {object} entry
 * @param {string|null} [entry.actorAccountId]
 * @param {object} entry.actor redacted actor snapshot, e.g. { accountId, role } or { type: 'host', serverId }
 * @param {string} entry.action short verb, e.g. "server.create", "channel.delete"
 * @param {string} entry.targetType one of the schema target types
 * @param {string} entry.targetId
 * @param {string|null} [entry.serverId]
 * @param {string|null} [entry.channelId]
 * @param {'success'|'denied'|'error'} [entry.result]
 * @param {object|null} [entry.details]
 */
export async function writeAuditLog(ctx, entry) {
  const {
    actorAccountId = null,
    actor,
    action,
    targetType,
    targetId,
    serverId = null,
    channelId = null,
    result = 'success',
    details = null,
  } = entry ?? {};
  if (typeof action !== 'string' || action.length < 1 || action.length > 80) {
    throw new TypeError('audit action must be 1..80 characters');
  }
  if (!TARGET_TYPES.has(targetType)) {
    throw new TypeError(`unknown audit targetType: ${targetType}`);
  }
  if (!RESULTS.has(result)) {
    throw new TypeError(`unknown audit result: ${result}`);
  }
  const id = uuidv7(ctx.now().getTime());
  await run(
    ctx.db,
    `INSERT INTO audit_logs
       (id, occurred_at, actor_account_id, actor_snapshot, action, target_type, target_id, server_id, channel_id, result, details_json)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    id,
    nowIso(ctx.now()),
    actorAccountId,
    JSON.stringify(actor ?? { type: 'system' }),
    action,
    targetType,
    String(targetId).slice(0, 255),
    serverId,
    channelId,
    result,
    details === null ? null : JSON.stringify(details),
  );
  return id;
}
