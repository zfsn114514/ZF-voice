// Infrastructure tests: error contract, router, version negotiation,
// rate limiting, idempotency, validation helpers and the memory D1 harness.

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

import { createApp } from '../src/app.js';
import { ApiError, ERROR_STATUS, errorBody } from '../src/http/errors.js';
import { readJsonBodyWithRaw, parsePagination, requireIdempotencyKey } from '../src/http/validate.js';
import { isUuid7, uuidv7, randomToken, sha256Hex } from '../src/auth/tokens.js';
import { createMemoryRateLimiter, rateLimitHeaders } from '../src/middleware/ratelimit.js';
import { runIdempotent } from '../src/middleware/idempotency.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { TEST_ORIGIN, makeRequest, readJson, createClock, seedAccount } from './helpers/requests.js';

const CONTRACT_ERROR_CODES = JSON.parse(
  readFileSync(fileURLToPath(new URL('../../../docs/contracts/error-codes.json', import.meta.url)), 'utf8'),
);

function registerTestRoutes(router) {
  router.get('/v1/test/ping', (ctx) => ctx.json({ ok: true, requestId: ctx.requestId }));
  router.post('/v1/test/ping', (ctx) => ctx.json({ ok: true, status: 'created' }, { status: 201 }));

  router.get('/v1/test/limited', (ctx) => {
    ctx.rateLimit('test.limited', { limit: 2, windowSeconds: 60, key: 'fixed-key' });
    return ctx.json({ ok: true });
  });

  router.post('/v1/test/idem', async (ctx) => {
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);
    return runIdempotent(ctx, {
      scope: 'test.idem',
      accountId: ctx.url.searchParams.get('accountId'),
      requestBody: raw,
      handler: async () => ({ status: 201, body: { echo: value, created: true } }),
    });
  });

  router.get('/v1/test/boom', () => {
    throw new Error('secret-token-abc should never leak');
  });

  router.get('/v1/test/other', () => {
    throw new ApiError('forbidden', 'You cannot do that');
  });
}

function makeTestApp(overrides = {}) {
  const db = overrides.db ?? createMemoryD1();
  const clock = overrides.clock ?? createClock();
  const app = createApp({
    db,
    now: clock.now,
    registerRoutes: registerTestRoutes,
    ...overrides.appOptions,
  });
  return { app, db, clock };
}

test('ERROR_STATUS matches docs/contracts/error-codes.json exactly', () => {
  const contract = Object.fromEntries(CONTRACT_ERROR_CODES.codes.map((entry) => [entry.code, entry.httpStatus]));
  assert.deepEqual(ERROR_STATUS, contract);
});

test('errorBody redacts unexpected errors and preserves ApiError details', () => {
  const reqId = uuidv7();
  const unknown = errorBody(new Error('database password is hunter2'), reqId);
  assert.equal(unknown.status, 500);
  assert.deepEqual(unknown.body, {
    error: { code: 'internal_error', message: 'Internal server error', requestId: reqId },
  });
  assert.ok(!JSON.stringify(unknown.body).includes('hunter2'));

  const known = errorBody(ApiError.validation('body.name', 'must be a string'), reqId);
  assert.equal(known.status, 400);
  assert.equal(known.body.error.code, 'validation_error');
  assert.deepEqual(known.body.error.details, { field: 'body.name', reason: 'must be a string' });
});

test('uuidv7 produces RFC 9562 values ordered by timestamp and unique tokens', () => {
  const earlier = uuidv7(1_700_000_000_000);
  const later = uuidv7(1_700_000_000_001);
  assert.ok(isUuid7(earlier));
  assert.ok(isUuid7(later));
  assert.ok(earlier < later, 'UUIDv7 timestamp prefix must be lexicographically ordered');
  assert.notEqual(uuidv7(), uuidv7());

  const token = randomToken();
  assert.ok(token.length >= 40 && token.length <= 64);
  assert.match(token, /^[A-Za-z0-9_-]+$/);
  assert.notEqual(randomToken(), token);
});

test('sha256Hex matches known vector', async () => {
  assert.equal(
    await sha256Hex('abc'),
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
  );
});

test('unknown routes return 404 not_found with redacted envelope and headers', async () => {
  const { app } = makeTestApp();
  const response = await makeRequest(app, 'GET', '/v1/does-not-exist');
  assert.equal(response.status, 404);
  const body = await readJson(response);
  assert.equal(body.error.code, 'not_found');
  assert.ok(isUuid7(body.error.requestId));
  assert.equal(response.headers.get('X-Request-Id'), body.error.requestId);
  assert.equal(response.headers.get('X-Protocol-Version'), '1');
  assert.equal(response.headers.get('Cache-Control'), 'no-store');
});

test('method not allowed returns 405 with Allow header', async () => {
  const { app } = makeTestApp();
  const response = await makeRequest(app, 'DELETE', '/v1/test/ping');
  assert.equal(response.status, 405);
  const body = await readJson(response);
  assert.equal(body.error.code, 'method_not_allowed');
  const allow = response.headers.get('Allow') ?? '';
  assert.ok(allow.includes('GET') && allow.includes('POST'), `unexpected Allow: ${allow}`);
});

test('protocol version negotiation rejects unsupported versions', async () => {
  const { app } = makeTestApp();
  const ok = await makeRequest(app, 'GET', '/v1/test/ping', { headers: { 'X-Protocol-Version': '1' } });
  assert.equal(ok.status, 200);

  const bad = await makeRequest(app, 'GET', '/v1/test/ping', { headers: { 'X-Protocol-Version': '2' } });
  assert.equal(bad.status, 426);
  const body = await readJson(bad);
  assert.equal(body.error.code, 'unsupported_version');
});

test('valid X-Request-Id is echoed; invalid value is replaced by a fresh UUIDv7', async () => {
  const { app } = makeTestApp();
  const provided = uuidv7();
  const echoed = await makeRequest(app, 'GET', '/v1/test/ping', { headers: { 'X-Request-Id': provided } });
  assert.equal(echoed.headers.get('X-Request-Id'), provided);

  const replaced = await makeRequest(app, 'GET', '/v1/test/ping', { headers: { 'X-Request-Id': 'not-a-uuid' } });
  const fresh = replaced.headers.get('X-Request-Id');
  assert.notEqual(fresh, 'not-a-uuid');
  assert.ok(isUuid7(fresh));
});

test('unexpected handler errors return redacted 500 internal_error', async () => {
  const { app } = makeTestApp();
  const response = await makeRequest(app, 'GET', '/v1/test/boom');
  assert.equal(response.status, 500);
  const body = await readJson(response);
  assert.equal(body.error.code, 'internal_error');
  assert.equal(body.error.message, 'Internal server error');
  assert.ok(!JSON.stringify(body).includes('secret-token-abc'));
});

test('ApiError with a known code keeps its status and message', async () => {
  const { app } = makeTestApp();
  const response = await makeRequest(app, 'GET', '/v1/test/other');
  assert.equal(response.status, 403);
  const body = await readJson(response);
  assert.equal(body.error.code, 'forbidden');
  assert.equal(body.error.message, 'You cannot do that');
});

test('rate limit returns X-RateLimit headers and 429 with Retry-After', async () => {
  const clock = createClock('2026-12-25T08:00:05.000Z');
  const { app } = makeTestApp({ clock });
  const first = await makeRequest(app, 'GET', '/v1/test/limited');
  assert.equal(first.status, 200);
  assert.equal(first.headers.get('X-RateLimit-Limit'), '2');
  assert.equal(first.headers.get('X-RateLimit-Remaining'), '1');
  const second = await makeRequest(app, 'GET', '/v1/test/limited');
  assert.equal(second.status, 200);
  assert.equal(second.headers.get('X-RateLimit-Remaining'), '0');

  const third = await makeRequest(app, 'GET', '/v1/test/limited');
  assert.equal(third.status, 429);
  const body = await readJson(third);
  assert.equal(body.error.code, 'rate_limited');
  assert.ok(Number(third.headers.get('Retry-After')) >= 1);
  assert.equal(third.headers.get('X-RateLimit-Remaining'), '0');

  // Next fixed window allows requests again.
  clock.advance(60);
  const nextWindow = await makeRequest(app, 'GET', '/v1/test/limited');
  assert.equal(nextWindow.status, 200);
});

test('memory rate limiter evicts expired and caps bucket count', () => {
  const limiter = createMemoryRateLimiter({ maxBuckets: 2 });
  const nowMs = 1_000_000;
  limiter.check('a', { limit: 1, windowSeconds: 10, nowMs });
  limiter.check('b', { limit: 1, windowSeconds: 10, nowMs });
  limiter.check('c', { limit: 1, windowSeconds: 10, nowMs });
  assert.ok(limiter.size <= 2);
  const headers = rateLimitHeaders(limiter.check('c', { limit: 5, windowSeconds: 10, nowMs }));
  assert.equal(headers['X-RateLimit-Limit'], '5');
});

test('idempotency replays identical requests and rejects payload reuse', async () => {
  const db = createMemoryD1();
  const clock = createClock();
  const accountId = await seedAccount(db);
  const { app } = makeTestApp({ db, clock });
  const key = uuidv7();
  const path = `/v1/test/idem?accountId=${accountId}`;
  const headers = { 'Idempotency-Key': key };

  const first = await makeRequest(app, 'POST', path, { body: { message: 'hello' }, headers });
  assert.equal(first.status, 201);
  assert.equal(first.headers.get('Idempotency-Replayed'), null);
  const firstBody = await readJson(first);
  assert.deepEqual(firstBody, { echo: { message: 'hello' }, created: true });

  const replay = await makeRequest(app, 'POST', path, { body: { message: 'hello' }, headers });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), firstBody);

  const conflict = await makeRequest(app, 'POST', path, { body: { message: 'different' }, headers });
  assert.equal(conflict.status, 409);
  assert.equal((await readJson(conflict)).error.code, 'idempotency_conflict');

  const stored = await db
    .prepare("SELECT COUNT(*) AS n FROM idempotency_keys WHERE scope = 'test.idem' AND account_id = ?")
    .bind(accountId)
    .first();
  assert.equal(stored.n, 1);

  // After the 24h TTL the same key may be used for a new payload.
  clock.advance(86_400 + 1);
  const afterExpiry = await makeRequest(app, 'POST', path, { body: { message: 'new' }, headers });
  assert.equal(afterExpiry.status, 201);
  assert.deepEqual((await readJson(afterExpiry)).echo, { message: 'new' });
});

test('idempotency requires a UUIDv7 Idempotency-Key header', async () => {
  const db = createMemoryD1();
  const accountId = await seedAccount(db);
  const { app } = makeTestApp({ db });
  const path = `/v1/test/idem?accountId=${accountId}`;

  const missing = await makeRequest(app, 'POST', path, { body: { a: 1 } });
  assert.equal(missing.status, 400);
  assert.equal((await readJson(missing)).error.code, 'bad_request');

  const malformed = await makeRequest(app, 'POST', path, {
    body: { a: 1 },
    headers: { 'Idempotency-Key': 'not-a-uuid' },
  });
  assert.equal(malformed.status, 400);
  assert.equal((await readJson(malformed)).error.code, 'bad_request');
});

test('validation helpers enforce pagination and idempotency conventions', () => {
  const url = (query) => new URL(`${TEST_ORIGIN}/v1/x${query}`);
  assert.deepEqual(parsePagination(url('')), { limit: 20, cursor: null });
  assert.deepEqual(parsePagination(url('?limit=100&cursor=abcd')), { limit: 100, cursor: 'abcd' });
  assert.throws(() => parsePagination(url('?limit=0')), (e) => e.code === 'validation_error');
  assert.throws(() => parsePagination(url('?limit=101')), (e) => e.code === 'validation_error');
  assert.throws(() => parsePagination(url('?limit=abc')), (e) => e.code === 'validation_error');
  assert.throws(() => parsePagination(url('?cursor=a')), (e) => e.code === 'validation_error');

  const req = (headers) => new Request(`${TEST_ORIGIN}/v1/x`, { method: 'POST', headers });
  assert.throws(() => requireIdempotencyKey(req({})), (e) => e.code === 'bad_request');
  assert.throws(() => requireIdempotencyKey(req({ 'Idempotency-Key': 'abc' })), (e) => e.code === 'bad_request');
  const id = uuidv7();
  assert.equal(requireIdempotencyKey(req({ 'Idempotency-Key': id })), id);
});

test('readJsonBodyWithRaw enforces size limits and rejects invalid JSON', async () => {
  const big = new Request(`${TEST_ORIGIN}/v1/x`, { method: 'POST', body: 'x'.repeat(600) });
  await assert.rejects(() => readJsonBodyWithRaw(big, { maxBytes: 500 }), (e) => e.code === 'payload_too_large');

  const bad = new Request(`${TEST_ORIGIN}/v1/x`, { method: 'POST', body: '{not json' });
  await assert.rejects(() => readJsonBodyWithRaw(bad), (e) => e.code === 'bad_request');

  const empty = new Request(`${TEST_ORIGIN}/v1/x`, { method: 'POST' });
  assert.deepEqual(await readJsonBodyWithRaw(empty), { value: {}, raw: '' });

  const arrayRejected = new Request(`${TEST_ORIGIN}/v1/x`, { method: 'POST', body: '[1,2]' });
  await assert.rejects(() => readJsonBodyWithRaw(arrayRejected), (e) => e.code === 'validation_error');
  const arrayAllowed = new Request(`${TEST_ORIGIN}/v1/x`, { method: 'POST', body: '[1,2]' });
  assert.deepEqual((await readJsonBodyWithRaw(arrayAllowed, { allowArray: true })).value, [1, 2]);
});

test('memory D1 harness applies all migrations with foreign keys enforced', async () => {
  const db = createMemoryD1();
  const tables = await db
    .prepare("SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
    .first();
  assert.ok(tables.n >= 17, `expected at least 17 tables, got ${tables.n}`);

  const fk = await db.prepare('PRAGMA foreign_keys').first();
  assert.equal(fk.foreign_keys, 1);

  const now = '2026-12-25T08:00:00.000Z';
  await assert.rejects(
    () =>
      db
        .prepare(
          `INSERT INTO channels (id, server_id, name, visibility, whitelist_enabled, max_members, status, created_at, updated_at)
           VALUES (?, ?, ?, 'public', 0, NULL, 'active', ?, ?)`,
        )
        .bind(uuidv7(), uuidv7(), 'orphan', now, now)
        .run(),
    /FOREIGN KEY constraint failed/,
  );
});

test('memory D1 batch rolls back on failure', async () => {
  const db = createMemoryD1();
  const id = uuidv7();
  const now = '2026-12-25T08:00:00.000Z';
  await assert.rejects(
    () =>
      db.batch([
        db
          .prepare(
            `INSERT INTO oauth_identities (id, account_id, provider, provider_subject, created_at, linked_at)
             VALUES (?, ?, 'github', ?, ?, ?)`,
          )
          .bind(id, uuidv7(), 'subject-1', now, now),
        db
          .prepare(
            `INSERT INTO oauth_identities (id, account_id, provider, provider_subject, created_at, linked_at)
             VALUES (?, ?, 'github', ?, ?, ?)`,
          )
          .bind(uuidv7(), uuidv7(), 'subject-2', now, now),
      ]),
    /FOREIGN KEY constraint failed/,
  );
  const count = await db.prepare('SELECT COUNT(*) AS n FROM oauth_identities').first();
  assert.equal(count.n, 0);
});
