// Tests for scheduled maintenance: 90-day message retention sweep, expired
// session/idempotency/OAuth-state cleanup, livestream offline transition and
// the Worker scheduled handler.

import test from 'node:test';
import assert from 'node:assert/strict';

import worker from '../src/index.js';
import {
  MAINTENANCE_BATCH_LIMIT,
  runMaintenance,
  runScheduledMaintenance,
} from '../src/maintenance.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { seedAccount, seedSession } from './helpers/requests.js';
import { uuidv7 } from '../src/auth/tokens.js';

const T0 = '2026-12-25T08:00:00.000Z';
const T1 = '2026-12-25T09:00:00.000Z';
const EXPIRED = '2026-12-25T08:30:00.000Z';
const FUTURE = '2026-12-26T08:00:00.000Z';
const HEX64 = 'a'.repeat(64);

async function seedWorld(db) {
  const ownerId = await seedAccount(db, { now: T0, displayName: 'Owner Alice' });
  const serverId = uuidv7();
  await db
    .prepare(
      `INSERT INTO servers
         (id, owner_account_id, name, secret_hash, status, public_endpoint, livekit_url,
          max_upload_bytes_per_user, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'active', ?, ?, ?, ?, ?)`,
    )
    .bind(
      serverId,
      ownerId,
      `Srv-${serverId.slice(-8)}`,
      HEX64,
      'https://voice.example.com',
      'wss://voice.example.com',
      5000000000,
      T0,
      T0,
    )
    .run();
  await db
    .prepare(
      `INSERT INTO server_memberships
         (id, server_id, account_id, role, status, banned_until_at, created_at, updated_at)
       VALUES (?, ?, ?, 'owner', 'active', NULL, ?, ?)`,
    )
    .bind(uuidv7(), serverId, ownerId, T0, T0)
    .run();
  const channelId = uuidv7();
  await db
    .prepare(
      `INSERT INTO channels
         (id, server_id, name, description, visibility, whitelist_enabled, max_members,
          status, created_at, updated_at)
       VALUES (?, ?, 'general', '', 'public', 0, 100, 'active', ?, ?)`,
    )
    .bind(channelId, serverId, T0, T0)
    .run();
  return { ownerId, serverId, channelId };
}

async function insertMessage(db, { accountId, serverId, channelId, expiresAt, createdAt = T0, body = 'hello' }) {
  const id = uuidv7();
  await db
    .prepare(
      `INSERT INTO messages
         (id, server_id, channel_id, sender_account_id, body, status, created_at, expires_at)
       VALUES (?, ?, ?, ?, ?, 'active', ?, ?)`,
    )
    .bind(id, serverId, channelId, accountId, body, createdAt, expiresAt)
    .run();
  return id;
}

async function insertAttachmentForMessage(db, { accountId, serverId, channelId, messageId }) {
  const id = uuidv7();
  await db
    .prepare(
      `INSERT INTO attachment_metadata
         (id, server_id, channel_id, uploader_account_id, message_id, file_name, mime_type,
          size_bytes, sha256, storage_key, status, created_at, committed_at)
       VALUES (?, ?, ?, ?, ?, 'notes.pdf', 'application/pdf', 1024, ?, 'host-key', 'committed', ?, ?)`,
    )
    .bind(id, serverId, channelId, accountId, messageId, HEX64, T0, T0)
    .run();
  return id;
}

async function insertLiveStream(db, { ownerId, serverId, channelId, state, expiresAt }) {
  const id = uuidv7();
  await db
    .prepare(
      `INSERT INTO live_streams
         (id, server_id, channel_id, request_id, host_account_id, title, cover_storage_key,
          viewer_count, state, approved_by_account_id, approved_at, heartbeat_at, expires_at,
          started_at, ended_at, created_at, updated_at)
       VALUES (?, ?, ?, NULL, ?, 'Test stream', NULL, 0, ?, ?, ?, ?, ?, ?, NULL, ?, ?)`,
    )
    .bind(
      id,
      serverId,
      channelId,
      ownerId,
      state,
      ownerId,
      T0,
      T0,
      expiresAt,
      state === 'live' ? T0 : null,
      T0,
      T0,
    )
    .run();
  return id;
}

async function count(db, sql, ...params) {
  const row = await db.prepare(sql).bind(...params).first();
  return Number(row?.n ?? 0);
}

test('runMaintenance sweeps expired rows, preserves live rows and audit logs, marks stale streams offline', async () => {
  const db = createMemoryD1();
  const { ownerId, serverId, channelId } = await seedWorld(db);

  // Messages: one expired, one retained. An attachment pointing at the
  // expired message must survive with message_id set to NULL.
  const expiredMessage = await insertMessage(db, {
    accountId: ownerId,
    serverId,
    channelId,
    expiresAt: EXPIRED,
    body: 'expired',
  });
  const retainedMessage = await insertMessage(db, {
    accountId: ownerId,
    serverId,
    channelId,
    expiresAt: FUTURE,
    body: 'retained',
  });
  const attachmentId = await insertAttachmentForMessage(db, {
    accountId: ownerId,
    serverId,
    channelId,
    messageId: expiredMessage,
  });

  // Audit log must never be deleted by maintenance.
  const auditId = uuidv7();
  await db
    .prepare(
      `INSERT INTO audit_logs
         (id, occurred_at, actor_account_id, actor_snapshot, action, target_type, target_id,
          result, details_json)
       VALUES (?, ?, ?, '{"id":"actor"}', 'message.delete', 'message', ?, 'success', NULL)`,
    )
    .bind(auditId, T0, ownerId, expiredMessage)
    .run();

  // Sessions: expired vs valid.
  const expiredSession = await seedSession(db, ownerId, { now: '2026-12-25T07:00:00.000Z', ttlSeconds: 60 });
  const validSession = await seedSession(db, ownerId, { now: T0, ttlSeconds: 7200 });

  // Idempotency keys (authenticated).
  await db
    .prepare(
      `INSERT INTO idempotency_keys
         (scope, account_id, key, request_hash, response_status, response_body_json, created_at, expires_at)
       VALUES ('messages.post', ?, 'expired-key', ?, 200, NULL, ?, ?),
              ('messages.post', ?, 'valid-key', ?, 200, NULL, ?, ?)`,
    )
    .bind(ownerId, HEX64, T0, EXPIRED, ownerId, HEX64, T0, FUTURE)
    .run();

  // OAuth states, link requests and public OAuth idempotency keys.
  const verifier = 'v'.repeat(43);
  await db
    .prepare(
      `INSERT INTO oauth_authorization_states
         (id, state_hash, provider, intent, link_account_id, redirect_uri, code_verifier, nonce, created_at, expires_at)
       VALUES (?, ?, 'github', 'login', NULL, 'https://voice.example.com/cb', ?, NULL, ?, ?),
              (?, ?, 'github', 'login', NULL, 'https://voice.example.com/cb', ?, NULL, ?, ?)`,
    )
    .bind(
      uuidv7(),
      'b'.repeat(64),
      verifier,
      T0,
      EXPIRED,
      uuidv7(),
      'c'.repeat(64),
      verifier,
      T0,
      FUTURE,
    )
    .run();
  await db
    .prepare(
      `INSERT INTO oauth_link_requests
         (id, token_hash, account_id, provider, provider_subject, display_name, avatar_url, created_at, expires_at)
       VALUES (?, ?, ?, 'github', 'sub-expired', 'Pending', NULL, ?, ?),
              (?, ?, ?, 'github', 'sub-valid', 'Pending', NULL, ?, ?)`,
    )
    .bind(
      uuidv7(),
      'd'.repeat(64),
      ownerId,
      T0,
      EXPIRED,
      uuidv7(),
      'e'.repeat(64),
      ownerId,
      T0,
      FUTURE,
    )
    .run();
  await db
    .prepare(
      `INSERT INTO oauth_idempotency_keys
         (scope, key, principal, request_hash, response_status, response_body_json, created_at, expires_at)
       VALUES ('oauth.start', 'expired-key', 'anon-1', ?, 200, NULL, ?, ?),
              ('oauth.start', 'valid-key', 'anon-2', ?, 200, NULL, ?, ?)`,
    )
    .bind(HEX64, T0, EXPIRED, HEX64, T0, FUTURE)
    .run();

  // Livestreams: expired live -> offline, fresh live stays live, ended untouched.
  const staleLiveId = await insertLiveStream(db, {
    ownerId,
    serverId,
    channelId,
    state: 'live',
    expiresAt: EXPIRED,
  });
  const freshLiveId = await insertLiveStream(db, {
    ownerId,
    serverId,
    channelId,
    state: 'live',
    expiresAt: FUTURE,
  });
  const endedId = await insertLiveStream(db, {
    ownerId,
    serverId,
    channelId,
    state: 'ended',
    expiresAt: null,
  });

  const result = await runMaintenance(db, { now: T1 });
  assert.equal(result.executedAt, T1);
  assert.equal(result.messagesDeleted, 1);
  assert.equal(result.sessionsDeleted, 1);
  assert.equal(result.idempotencyKeysDeleted, 1);
  assert.equal(result.oauthIdempotencyKeysDeleted, 1);
  assert.equal(result.oauthAuthorizationStatesDeleted, 1);
  assert.equal(result.oauthLinkRequestsDeleted, 1);
  assert.equal(result.livestreamsMarkedOffline, 1);
  assert.deepEqual(result.batchLimited, []);

  // Message retention: expired body gone, retained kept.
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM messages WHERE id = ?', expiredMessage), 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM messages WHERE id = ?', retainedMessage), 1);
  const attachment = await db
    .prepare('SELECT message_id FROM attachment_metadata WHERE id = ?')
    .bind(attachmentId)
    .first();
  assert.equal(attachment.message_id, null, 'attachment metadata survives with message_id cleared');

  // Audit log survives.
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM audit_logs WHERE id = ?', auditId), 1);

  // Sessions and idempotency keys.
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions WHERE id = ?', expiredSession.sessionId), 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions WHERE id = ?', validSession.sessionId), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM idempotency_keys'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM idempotency_keys WHERE key = ?', 'valid-key'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_authorization_states'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_link_requests'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_idempotency_keys'), 1);

  // Livestream state machine.
  const stateOf = async (id) =>
    (await db.prepare('SELECT state, updated_at FROM live_streams WHERE id = ?').bind(id).first());
  assert.deepEqual(await stateOf(staleLiveId), { state: 'offline', updated_at: T1 });
  assert.equal((await stateOf(freshLiveId)).state, 'live');
  assert.equal((await stateOf(endedId)).state, 'ended');

  // Second run is a no-op (idempotent, nothing resurrected).
  const again = await runMaintenance(db, { now: T1 });
  assert.equal(again.messagesDeleted, 0);
  assert.equal(again.sessionsDeleted, 0);
  assert.equal(again.idempotencyKeysDeleted, 0);
  assert.equal(again.oauthIdempotencyKeysDeleted, 0);
  assert.equal(again.oauthAuthorizationStatesDeleted, 0);
  assert.equal(again.oauthLinkRequestsDeleted, 0);
  assert.equal(again.livestreamsMarkedOffline, 0);
});

test('runMaintenance bounds each run by batchLimit and maxBatches, leaving the rest for the next run', async () => {
  const db = createMemoryD1();
  const { ownerId, serverId, channelId } = await seedWorld(db);
  const ids = [];
  for (let i = 0; i < 5; i += 1) {
    ids.push(await insertMessage(db, { accountId: ownerId, serverId, channelId, expiresAt: EXPIRED }));
  }

  const first = await runMaintenance(db, { now: T1, batchLimit: 2, maxBatches: 2 });
  assert.equal(first.messagesDeleted, 4);
  assert.deepEqual(first.batchLimited, ['messages']);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM messages'), 1);

  const second = await runMaintenance(db, { now: T1, batchLimit: 2, maxBatches: 2 });
  assert.equal(second.messagesDeleted, 1);
  assert.deepEqual(second.batchLimited, []);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM messages'), 0);

  // Defaults are exported for operators/tests and remain bounded.
  assert.equal(MAINTENANCE_BATCH_LIMIT, 500);
});

test('runMaintenance rejects missing DB and invalid clock values', async () => {
  await assert.rejects(() => runMaintenance(null), /D1 binding/);
  const db = createMemoryD1();
  await assert.rejects(() => runMaintenance(db, { now: 'not-a-date' }), /valid time/);
});

test('scheduled handler runs maintenance with env.DB and logs redacted failures', async () => {
  const db = createMemoryD1();
  const { ownerId, serverId, channelId } = await seedWorld(db);
  // Expired well before the real wall clock so the scheduled handler (which
  // uses the current time, not a test clock) deletes it.
  await insertMessage(db, {
    accountId: ownerId,
    serverId,
    channelId,
    createdAt: '2026-12-01T00:00:00.000Z',
    expiresAt: '2026-12-02T00:00:00.000Z',
  });

  await worker.scheduled({ scheduledTime: Date.parse(T1) }, { DB: db }, {});
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM messages'), 0);

  const logs = [];
  const log = {
    info: (line) => logs.push(line),
    error: (line) => logs.push(line),
  };

  // Missing DB binding is reported and skipped without throwing.
  assert.equal(await runScheduledMaintenance({}, { log }), null);
  const skipped = JSON.parse(logs.at(-1));
  assert.equal(skipped.event, 'maintenance_skipped');
  assert.equal(skipped.reason, 'db_not_configured');

  // A DB failure is logged with only error name/code (never the raw message
  // or bound values) and rethrown so the platform records the failure.
  const secretMarker = 'secret-token-should-not-be-logged';
  const failingDb = {
    prepare() {
      return {
        bind() {
          return {
            async run() {
              const error = new Error(`boom ${secretMarker}`);
              error.code = 'D1_ERROR';
              throw error;
            },
          };
        },
      };
    },
  };
  await assert.rejects(() => runScheduledMaintenance({ DB: failingDb }, { log }), /boom/);
  const failedLine = logs.at(-1);
  assert.ok(!failedLine.includes(secretMarker), 'failure log must not include the raw error message');
  const failed = JSON.parse(failedLine);
  assert.equal(failed.event, 'maintenance_failed');
  assert.equal(failed.name, 'Error');
  assert.equal(failed.code, 'D1_ERROR');
});

test('scheduled 维护在配置 VOICE_SYNC_SECRET 时执行对账并回写本地账号', async () => {
  const db = createMemoryD1();
  const localId = uuidv7();
  await db
    .prepare(
      `INSERT INTO accounts (id, username, display_name, status, platform_role, token_epoch, is_guest, pushed_to_site, created_at, updated_at)
       VALUES (?, 'guest-w3', '访客', 'active', 'user', 0, 1, 0, '2026-12-25T08:00:00.000Z', '2026-12-25T08:00:00.000Z')`,
    )
    .bind(localId)
    .run();

  const calls = [];
  const fetchImpl = async (url) => {
    calls.push(url);
    if (url.includes('/snapshot')) {
      return { ok: true, status: 200, json: async () => ({ ok: true, cursor: '', records: [] }) };
    }
    return { ok: true, status: 200, json: async () => ({ ok: true }) };
  };
  const logs = [];
  const log = { info: (l) => logs.push(l), error: (l) => logs.push(l) };

  await runScheduledMaintenance(
    { DB: db, VOICE_SYNC_SECRET: 'abcdef0123456789abcdef0123456789abcdef01' },
    { log, fetchImpl },
  );

  assert.ok(calls.some((u) => u.includes('/sync/apply')), '本地新账号应回写站点');
  const row = (await db.prepare('SELECT pushed_to_site FROM accounts WHERE id = ?').bind(localId).all()).results[0];
  assert.equal(row.pushed_to_site, 1);
});

test('对账站点不可达只记 reconcile_failed，不中断保留任务也不抛出', async () => {
  const db = createMemoryD1();
  const fetchImpl = async () => {
    throw new Error('site unreachable');
  };
  const logs = [];
  const log = { info: (l) => logs.push(l), error: (l) => logs.push(l) };

  await runScheduledMaintenance(
    { DB: db, VOICE_SYNC_SECRET: 'abcdef0123456789abcdef0123456789abcdef01' },
    { log, fetchImpl },
  );

  assert.ok(logs.some((l) => l.includes('reconcile_failed')));
});
