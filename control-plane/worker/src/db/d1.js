// D1 access helpers. All SQL uses snake_case columns; routes map rows to
// camelCase JSON explicitly (contract §1.3).

import { ApiError } from '../http/errors.js';
import { base64UrlDecode, base64UrlEncode } from '../auth/tokens.js';

/**
 * RFC3339 UTC with fixed 3-digit fractional seconds, e.g. 2026-12-25T07:00:00.000Z.
 * Fixed width keeps lexicographic order equal to chronological order in SQLite
 * TEXT columns (contract §1.4 accepts 1..9 digits; writers must be consistent).
 */
export function nowIso(now = new Date()) {
  const d = now instanceof Date ? now : new Date(now);
  return d.toISOString();
}

export function addSecondsIso(now, seconds) {
  const d = now instanceof Date ? now : new Date(now);
  return new Date(d.getTime() + seconds * 1000).toISOString();
}

export function isUniqueConstraintError(error) {
  const message = String(error?.message ?? error ?? '');
  return /UNIQUE constraint failed|PRIMARY KEY constraint failed|SQLITE_CONSTRAINT_(UNIQUE|PRIMARYKEY)/i.test(message);
}

export function isForeignKeyConstraintError(error) {
  const message = String(error?.message ?? error ?? '');
  return /FOREIGN KEY constraint failed|SQLITE_CONSTRAINT_FOREIGNKEY/i.test(message);
}

export async function first(db, sql, ...params) {
  if (!db) throw new Error('D1 binding is not configured');
  const row = await db.prepare(sql).bind(...params).first();
  return row ?? null;
}

export async function all(db, sql, ...params) {
  if (!db) throw new Error('D1 binding is not configured');
  const result = await db.prepare(sql).bind(...params).all();
  return result?.results ?? [];
}

export async function run(db, sql, ...params) {
  if (!db) throw new Error('D1 binding is not configured');
  return db.prepare(sql).bind(...params).run();
}

/**
 * Opaque cursor bound to a scope. Contract §1.7: cursors are bound to the
 * requesting principal and query scope; invalid / cross-scope cursors return
 * `bad_request`.
 */
export function encodeCursor(scope, payload) {
  return base64UrlEncode(new TextEncoder().encode(JSON.stringify({ v: 1, scope, ...payload })));
}

export function decodeCursor(scope, cursor) {
  if (typeof cursor !== 'string') {
    throw new ApiError('bad_request', 'Invalid cursor');
  }
  let decoded;
  try {
    decoded = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(base64UrlDecode(cursor)));
  } catch {
    throw new ApiError('bad_request', 'Invalid cursor');
  }
  if (!decoded || typeof decoded !== 'object' || decoded.v !== 1 || decoded.scope !== scope) {
    throw new ApiError('bad_request', 'Invalid cursor for this resource');
  }
  return decoded;
}

/** Splits an oversized rows array into a page plus `hasMore`. */
export function paginate(rows, limit) {
  const hasMore = rows.length > limit;
  return { items: hasMore ? rows.slice(0, limit) : rows, hasMore };
}
