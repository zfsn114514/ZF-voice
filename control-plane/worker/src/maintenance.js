// Scheduled data-retention maintenance (E-01 message retention sweep, F-02
// livestream offline transition, expired ephemeral tokens).
//
// Invoked from the Worker `scheduled` handler (index.js). Every statement is
// bounded by (expires_at <= now) predicates and processed in batches so one
// run cannot hold a huge transaction; leftover rows are picked up by the next
// scheduled run. Audit logs and account rows are never touched here.

import { nowIso } from './db/d1.js';
import { reconcileOnce } from './sync/reconcile.js';

export const MAINTENANCE_BATCH_LIMIT = 500;
export const MAINTENANCE_MAX_BATCHES = 20;

// Each entry deletes at most `batchLimit` expired rows per batch. `messages`
// is the explicit 90-day retention sweep (DATA_MODEL §4: expires_at is not a
// permanent history guarantee). `sessions` only removes already-expired
// sessions; revoked-but-unexpired rows stay until their natural expiry so
// logout/revocation behavior and audit correlation are unchanged.
const EXPIRY_SWEEPS = Object.freeze([
  {
    key: 'messagesDeleted',
    table: 'messages',
    sql: `DELETE FROM messages
           WHERE id IN (
             SELECT id FROM messages
              WHERE expires_at <= ?
              ORDER BY expires_at ASC, id ASC
              LIMIT ?
           )`,
  },
  {
    key: 'sessionsDeleted',
    table: 'sessions',
    sql: `DELETE FROM sessions
           WHERE id IN (
             SELECT id FROM sessions
              WHERE expires_at <= ?
              ORDER BY expires_at ASC, id ASC
              LIMIT ?
           )`,
  },
  {
    key: 'idempotencyKeysDeleted',
    table: 'idempotency_keys',
    sql: `DELETE FROM idempotency_keys
           WHERE rowid IN (
             SELECT rowid FROM idempotency_keys
              WHERE expires_at <= ?
              ORDER BY expires_at ASC
              LIMIT ?
           )`,
  },
  {
    key: 'oauthIdempotencyKeysDeleted',
    table: 'oauth_idempotency_keys',
    sql: `DELETE FROM oauth_idempotency_keys
           WHERE rowid IN (
             SELECT rowid FROM oauth_idempotency_keys
              WHERE expires_at <= ?
              ORDER BY expires_at ASC
              LIMIT ?
           )`,
  },
  {
    key: 'oauthAuthorizationStatesDeleted',
    table: 'oauth_authorization_states',
    sql: `DELETE FROM oauth_authorization_states
           WHERE id IN (
             SELECT id FROM oauth_authorization_states
              WHERE expires_at <= ?
              ORDER BY expires_at ASC, id ASC
              LIMIT ?
           )`,
  },
  {
    key: 'oauthLinkRequestsDeleted',
    table: 'oauth_link_requests',
    sql: `DELETE FROM oauth_link_requests
           WHERE id IN (
             SELECT id FROM oauth_link_requests
              WHERE expires_at <= ?
              ORDER BY expires_at ASC, id ASC
              LIMIT ?
           )`,
  },
]);

async function deleteExpiredBatched(db, sql, nowText, batchLimit, maxBatches) {
  let deleted = 0;
  let batches = 0;
  while (batches < maxBatches) {
    const result = await db.prepare(sql).bind(nowText, batchLimit).run();
    const changes = Number(result?.meta?.changes ?? 0);
    deleted += changes;
    batches += 1;
    if (changes < batchLimit) break;
  }
  return { deleted, batchLimited: batches >= maxBatches };
}

// A live stream whose heartbeat lease expired (three missed 15 s heartbeats)
// is marked offline. The explicit `state = 'live'` guard makes this idempotent
// and never resurrects ended/offline streams.
const MARK_OFFLINE_SQL = `UPDATE live_streams
                             SET state = 'offline', updated_at = ?
                           WHERE id IN (
                             SELECT id FROM live_streams
                              WHERE state = 'live'
                                AND expires_at IS NOT NULL
                                AND expires_at <= ?
                              ORDER BY expires_at ASC, id ASC
                              LIMIT ?
                           )`;

async function markLivestreamsOffline(db, nowText, batchLimit, maxBatches) {
  let updated = 0;
  let batches = 0;
  while (batches < maxBatches) {
    const result = await db.prepare(MARK_OFFLINE_SQL).bind(nowText, nowText, batchLimit).run();
    const changes = Number(result?.meta?.changes ?? 0);
    updated += changes;
    batches += 1;
    if (changes < batchLimit) break;
  }
  return { updated, batchLimited: batches >= maxBatches };
}

/**
 * Runs one bounded maintenance pass.
 *
 * @param {object} db D1-compatible database binding
 * @param {object} [options]
 * @param {Date|string|number} [options.now] current time (default: new Date())
 * @param {number} [options.batchLimit] rows deleted per statement batch
 * @param {number} [options.maxBatches] maximum batches per table per run
 */
export async function runMaintenance(db, { now = new Date(), batchLimit, maxBatches } = {}) {
  if (!db) throw new Error('D1 binding is not configured');
  const nowDate = now instanceof Date ? now : new Date(now);
  if (Number.isNaN(nowDate.getTime())) throw new Error('maintenance now must be a valid time');
  const nowText = nowIso(nowDate);
  const limit = positiveInt(batchLimit, MAINTENANCE_BATCH_LIMIT, 10_000);
  const max = positiveInt(maxBatches, MAINTENANCE_MAX_BATCHES, 1_000);

  const summary = { executedAt: nowText, batchLimited: [] };
  for (const sweep of EXPIRY_SWEEPS) {
    const { deleted, batchLimited } = await deleteExpiredBatched(db, sweep.sql, nowText, limit, max);
    summary[sweep.key] = deleted;
    if (batchLimited) summary.batchLimited.push(sweep.table);
  }

  const offline = await markLivestreamsOffline(db, nowText, limit, max);
  summary.livestreamsMarkedOffline = offline.updated;
  if (offline.batchLimited) summary.batchLimited.push('live_streams');
  return summary;
}

function positiveInt(value, fallback, max) {
  if (!Number.isInteger(value) || value < 1) return fallback;
  return Math.min(value, max);
}

/**
 * Worker scheduled-handler entry point. Resolves DB from `env.DB`, runs one
 * bounded pass and returns its summary (or null when DB is unavailable).
 * Errors are logged with redacted fields only (no SQL params, tokens or
 * bodies) and rethrown so the platform records the failed invocation.
 */
export async function runScheduledMaintenance(env, { now, log = console, fetchImpl } = {}) {
  const db = env?.DB;
  if (!db) {
    log.error(JSON.stringify({ level: 'error', event: 'maintenance_skipped', reason: 'db_not_configured' }));
    return null;
  }
  try {
    const result = await runMaintenance(db, { now: now ?? new Date() });
    const changed =
      result.messagesDeleted +
      result.sessionsDeleted +
      result.idempotencyKeysDeleted +
      result.oauthIdempotencyKeysDeleted +
      result.oauthAuthorizationStatesDeleted +
      result.oauthLinkRequestsDeleted +
      result.livestreamsMarkedOffline;
    if (changed > 0) {
      log.info(JSON.stringify({ level: 'info', event: 'maintenance_completed', ...result }));
    }

    // 镜像对账：拉站点快照 upsert + 回写本地新账号。站点不可达只记日志，不影响保留任务。
    // 注意：必须在本函数返回之前执行，不能落在 return 之后。
    if (env?.VOICE_SYNC_SECRET) {
      try {
        const reconcileSummary = await reconcileOnce(env, { db, log, fetchImpl });
        if (reconcileSummary.records > 0 || reconcileSummary.pushed > 0) {
          log.info(JSON.stringify({ level: 'info', event: 'reconcile_completed', ...reconcileSummary }));
        }
      } catch (error) {
        log.error(
          JSON.stringify({
            level: 'error',
            event: 'reconcile_failed',
            name: error?.name ?? 'Error',
            message: error?.message ?? null,
            code: error?.code ?? null,
          }),
        );
      }
    }
    return result;
  } catch (error) {
    log.error(
      JSON.stringify({
        level: 'error',
        event: 'maintenance_failed',
        name: error?.name ?? 'Error',
        code: error?.code ?? null,
      }),
    );
    throw error;
  }
}
