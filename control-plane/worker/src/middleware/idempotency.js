// Idempotency-Key support for create / credential-issuing POST endpoints
// (contract §1.8). Backed by the D1 `idempotency_keys` table for authenticated
// account principals. Guest principals have no account_id and must use their
// domain-specific idempotency column (e.g. messages.idempotency_key_hash).

import { ApiError } from '../http/errors.js';
import { sha256Hex } from '../auth/tokens.js';
import { requireIdempotencyKey } from '../http/validate.js';
import { addSecondsIso, first, nowIso, run } from '../db/d1.js';

/**
 * Executes `handler` at most once per (scope, accountId, Idempotency-Key).
 *
 * The handler returns `{ status?, body?, headers? }` describing the normal
 * response. A replay returns the stored status/body with
 * `Idempotency-Replayed: true`. Reusing a key with a different request
 * fingerprint returns `409 idempotency_conflict`.
 *
 * @param {object} ctx route context (provides request, db, now, json, empty)
 * @param {object} options
 * @param {string} options.scope stable scope name, e.g. "servers.create"
 * @param {string} options.accountId authenticated account UUIDv7
 * @param {string} options.requestBody raw request body text used for hashing
 * @param {(ctx: object) => Promise<{status?: number, body?: unknown, headers?: object}>} options.handler
 * @param {number} [options.ttlSeconds]
 */
export async function runIdempotent(ctx, options) {
  const {
    scope,
    accountId,
    requestBody,
    handler,
    ttlSeconds = 86_400,
  } = options;
  if (typeof scope !== 'string' || scope.length === 0 || scope.length > 64) {
    throw new TypeError('runIdempotent requires a scope of 1..64 characters');
  }
  if (typeof accountId !== 'string' || accountId.length === 0) {
    throw new TypeError('runIdempotent requires a non-empty accountId');
  }
  if (typeof handler !== 'function') {
    throw new TypeError('runIdempotent requires a handler function');
  }

  const key = requireIdempotencyKey(ctx.request);
  const requestHash = await sha256Hex(`${ctx.method} ${ctx.url.pathname}\n${requestBody ?? ''}`);
  const now = ctx.now();
  const nowText = nowIso(now);

  const existing = await first(
    ctx.db,
    `SELECT request_hash, response_status, response_body_json, expires_at
       FROM idempotency_keys
      WHERE scope = ? AND account_id = ? AND key = ?`,
    scope,
    accountId,
    key,
  );

  if (existing) {
    if (existing.expires_at <= nowText) {
      await run(
        ctx.db,
        'DELETE FROM idempotency_keys WHERE scope = ? AND account_id = ? AND key = ?',
        scope,
        accountId,
        key,
      );
    } else if (existing.request_hash !== requestHash) {
      throw new ApiError('idempotency_conflict', 'Idempotency-Key was reused with a different request payload or principal');
    } else {
      return replay(ctx, existing);
    }
  }

  const result = await handler(ctx);
  const status = result?.status ?? 200;
  const body = result?.body ?? null;
  const headers = result?.headers ?? {};
  const serialized = body === null || body === undefined ? null : JSON.stringify(body);

  // INSERT OR IGNORE makes concurrent duplicates converge on the first stored
  // response instead of overwriting it.
  const insert = await run(
    ctx.db,
    `INSERT OR IGNORE INTO idempotency_keys
       (scope, account_id, key, request_hash, response_status, response_body_json, created_at, expires_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
    scope,
    accountId,
    key,
    requestHash,
    status,
    serialized,
    nowText,
    addSecondsIso(now, ttlSeconds),
  );

  if ((insert?.meta?.changes ?? 0) === 0) {
    const winner = await first(
      ctx.db,
      `SELECT request_hash, response_status, response_body_json, expires_at
         FROM idempotency_keys
        WHERE scope = ? AND account_id = ? AND key = ?`,
      scope,
      accountId,
      key,
    );
    if (winner) {
      if (winner.request_hash !== requestHash) {
        throw new ApiError('idempotency_conflict', 'Idempotency-Key was reused with a different request payload or principal');
      }
      return replay(ctx, winner);
    }
  }

  return respond(ctx, { status, body, headers, replayed: false });
}

function replay(ctx, row) {
  const body = row.response_body_json ? JSON.parse(row.response_body_json) : null;
  return respond(ctx, {
    status: row.response_status,
    body,
    headers: {},
    replayed: true,
  });
}

function respond(ctx, { status, body, headers, replayed }) {
  const finalHeaders = { ...headers };
  if (replayed) finalHeaders['Idempotency-Replayed'] = 'true';
  if (body === null || status === 204) {
    return ctx.empty(status, finalHeaders);
  }
  return ctx.json(body, { status, headers: finalHeaders });
}
