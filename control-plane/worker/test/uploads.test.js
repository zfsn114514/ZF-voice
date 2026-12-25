// Tests for upload authorization and attachment metadata routes
// (contract docs/contracts/paths/uploads.yaml). The owner host data plane
// `/v1/host/*` is intentionally out of scope for the Worker and must 404.

import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';

import { createApp } from '../src/app.js';
import { registerMessageRoutes } from '../src/routes/messages.js';
import { registerUploadRoutes } from '../src/routes/uploads.js';
import { uuidv7 } from '../src/auth/tokens.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';
const SECRET = 'unit-test-upload-secret-0123456789abcdef';
const ENV = { UPLOAD_TOKEN_SECRET: SECRET };
const SHA = 'a'.repeat(64);

const AUTH_KEYS = [
  'channelId',
  'chunkSize',
  'expiresAt',
  'maxBytes',
  'serverId',
  'uploadToken',
  'uploadUrl',
  'userId',
];
const ATTACHMENT_KEYS = [
  'attachmentId',
  'channelId',
  'createdAt',
  'deletedAt',
  'downloadUrl',
  'filename',
  'mimeType',
  'serverId',
  'sha256Hex',
  'sizeBytes',
  'uploaderId',
];

// ---------------------------------------------------------------------------
// Local seed helpers (helpers/ is read-only for this task)
// ---------------------------------------------------------------------------

function makeApp(db, clock) {
  return createApp({
    db,
    now: clock.now,
    registerRoutes: (router, deps) => {
      registerMessageRoutes(router, deps);
      registerUploadRoutes(router, deps);
    },
  });
}

async function addServerMember(db, serverId, accountId, role = 'member', overrides = {}) {
  await db
    .prepare(
      `INSERT INTO server_memberships
         (id, server_id, account_id, role, status, banned_until_at, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      uuidv7(),
      serverId,
      accountId,
      role,
      overrides.status ?? 'active',
      overrides.bannedUntilAt ?? null,
      T0,
      T0,
    )
    .run();
}

async function seedServer(db, ownerId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  const publicEndpoint =
    overrides.publicEndpoint === undefined ? 'https://voice.example.com' : overrides.publicEndpoint;
  const livekitUrl =
    overrides.livekitUrl === undefined ? 'wss://voice.example.com' : overrides.livekitUrl;
  await db
    .prepare(
      `INSERT INTO servers
         (id, owner_account_id, name, secret_hash, status, public_endpoint, livekit_url,
          max_upload_bytes_per_user, created_at, updated_at)
       VALUES (?, ?, ?, ?, 'active', ?, ?, ?, ?, ?)`,
    )
    .bind(
      id,
      ownerId,
      overrides.name ?? `Srv-${id.slice(-12)}`,
      'a'.repeat(64),
      publicEndpoint,
      livekitUrl,
      overrides.maxUploadBytesPerUser ?? 5000000000,
      T0,
      T0,
    )
    .run();
  await addServerMember(db, id, ownerId, 'owner');
  return id;
}

async function seedChannel(db, serverId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  await db
    .prepare(
      `INSERT INTO channels
         (id, server_id, name, description, visibility, whitelist_enabled, max_members,
          status, created_at, updated_at)
       VALUES (?, ?, ?, '', ?, ?, 100, 'active', ?, ?)`,
    )
    .bind(
      id,
      serverId,
      overrides.name ?? `ch-${id.slice(-10)}`,
      overrides.visibility ?? 'public',
      overrides.whitelistEnabled ? 1 : 0,
      T0,
      T0,
    )
    .run();
  return id;
}

async function addChannelMember(db, serverId, channelId, accountId) {
  await db
    .prepare(
      `INSERT INTO channel_members (server_id, channel_id, account_id, joined_at)
       VALUES (?, ?, ?, ?)`,
    )
    .bind(serverId, channelId, accountId, T0)
    .run();
}

async function seedAttachment(db, serverId, channelId, uploaderId, overrides = {}) {
  const id = overrides.id ?? uuidv7();
  const status = overrides.status ?? 'committed';
  const createdAt = overrides.createdAt ?? T0;
  const committedAt = status === 'committed' ? createdAt : null;
  await db
    .prepare(
      `INSERT INTO attachment_metadata
         (id, server_id, channel_id, uploader_account_id, message_id, file_name, mime_type,
          size_bytes, sha256, storage_key, status, created_at, committed_at, deleted_at, expires_at)
       VALUES (?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)`,
    )
    .bind(
      id,
      serverId,
      channelId,
      uploaderId,
      overrides.fileName ?? 'notes.pdf',
      overrides.mimeType ?? 'application/pdf',
      overrides.sizeBytes ?? 1024,
      overrides.sha256 ?? SHA,
      overrides.storageKey ?? 'host-internal/storage-key-0001',
      status,
      createdAt,
      committedAt,
      overrides.deletedAt ?? null,
    )
    .run();
  return id;
}

async function seedWorld(db, serverOverrides = {}) {
  const ownerId = await seedAccount(db, { now: T0, displayName: 'Owner Alice' });
  const ownerSession = await seedSession(db, ownerId, { now: T0 });
  const serverId = await seedServer(db, ownerId, serverOverrides);
  const channelId = await seedChannel(db, serverId, { name: 'general' });
  return { ownerId, ownerSession, serverId, channelId };
}

function uploadBody(overrides = {}) {
  return {
    filename: 'notes.pdf',
    mimeType: 'application/pdf',
    sizeBytes: 5_000_000_000,
    sha256Hex: SHA,
    ...overrides,
  };
}

function authorize(app, channelId, token, body = uploadBody(), { key = uuidv7(), env = ENV } = {}) {
  const headers = {};
  if (key !== null) headers['Idempotency-Key'] = key;
  return makeRequest(app, 'POST', `/v1/channels/${channelId}/attachments/upload-authorization`, {
    token,
    headers,
    body,
    env,
  });
}

// ---------------------------------------------------------------------------
// POST /v1/channels/:channelId/attachments/upload-authorization
// ---------------------------------------------------------------------------

test('upload authorization issues contract-shaped 5 GB / 8 MiB token and writes redacted audit', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  const response = await authorize(app, channelId, ownerSession.token);
  assert.equal(response.status, 201);
  assert.equal(response.headers.get('X-RateLimit-Limit'), '60');
  const body = await readJson(response);

  assert.deepEqual(Object.keys(body).sort(), AUTH_KEYS);
  assert.equal(body.uploadUrl, 'https://voice.example.com/v1/host/uploads');
  assert.equal(body.serverId, serverId);
  assert.equal(body.channelId, channelId);
  assert.equal(body.userId, ownerId);
  assert.equal(body.maxBytes, 5_000_000_000);
  assert.equal(body.chunkSize, 8_388_608);
  assert.equal(body.expiresAt, '2026-12-25T08:15:00.000Z');

  // Token is opaque (not a UUIDv7) and verifiable with the same secret.
  assert.equal(body.uploadToken.length >= 16 && body.uploadToken.length <= 4096, true);
  assert.ok(!/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(body.uploadToken));
  const parts = body.uploadToken.split('.');
  assert.equal(parts.length, 2);
  const [payloadPart, signaturePart] = parts;
  const expectedSignature = createHmac('sha256', SECRET).update(payloadPart).digest('base64url');
  assert.equal(signaturePart, expectedSignature);

  const payload = JSON.parse(Buffer.from(payloadPart, 'base64url').toString('utf8'));
  assert.equal(payload.typ, 'zfvoice-upload-v1');
  assert.equal(payload.serverId, serverId);
  assert.equal(payload.channelId, channelId);
  assert.equal(payload.userId, ownerId);
  assert.equal(payload.maxBytes, 5_000_000_000);
  assert.equal(payload.chunkSize, 8_388_608);
  assert.equal(payload.iat, Math.floor(new Date(T0).getTime() / 1000));
  assert.equal(payload.exp, payload.iat + 900);
  assert.match(payload.jti, /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);

  // Audit row exists and never contains the issued token.
  const audit = await db
    .prepare("SELECT * FROM audit_logs WHERE action = 'upload.authorization.issue'")
    .all();
  assert.equal(audit.results.length, 1);
  const row = audit.results[0];
  assert.equal(row.target_type, 'upload_session');
  assert.equal(row.target_id, payload.jti);
  assert.equal(row.actor_account_id, ownerId);
  assert.equal(row.server_id, serverId);
  assert.equal(row.channel_id, channelId);
  assert.equal(row.result, 'success');
  assert.ok(!row.details_json.includes(body.uploadToken));
  assert.ok(!row.details_json.includes(payloadPart));
  assert.ok(!row.actor_snapshot.includes(body.uploadToken));
  assert.equal(JSON.parse(row.details_json).sizeBytes, 5_000_000_000);

  // Idempotency record was stored for the account principal.
  const idem = await db
    .prepare("SELECT COUNT(*) AS n FROM idempotency_keys WHERE scope = 'uploads.authorize' AND account_id = ?")
    .bind(ownerId)
    .first();
  assert.equal(idem.n, 1);
});

test('upload URL prefers public_endpoint and falls back to livekit_url host; 503 when neither exists', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerSession } = await seedWorld(db, {
    publicEndpoint: 'https://public.example.com:8443',
    livekitUrl: 'wss://signal.example.com',
  });
  const app = makeApp(db, clock);

  const preferred = await authorize(app, channelId, ownerSession.token);
  assert.equal(preferred.status, 201);
  assert.equal((await readJson(preferred)).uploadUrl, 'https://public.example.com:8443/v1/host/uploads');

  await db
    .prepare('UPDATE servers SET public_endpoint = NULL WHERE id = ?')
    .bind(serverId)
    .run();
  const fallback = await authorize(app, channelId, ownerSession.token);
  assert.equal(fallback.status, 201);
  assert.equal((await readJson(fallback)).uploadUrl, 'https://signal.example.com/v1/host/uploads');

  await db
    .prepare('UPDATE servers SET livekit_url = NULL WHERE id = ?')
    .bind(serverId)
    .run();
  const unconfigured = await authorize(app, channelId, ownerSession.token);
  assert.equal(unconfigured.status, 503);
  assert.equal((await readJson(unconfigured)).error.code, 'service_unavailable');
});

test('upload authorization fails closed with 503 when UPLOAD_TOKEN_SECRET is missing', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { channelId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  const noSecret = await authorize(app, channelId, ownerSession.token, uploadBody(), { env: {} });
  assert.equal(noSecret.status, 503);
  const body = await readJson(noSecret);
  assert.equal(body.error.code, 'service_unavailable');

  const emptySecret = await authorize(app, channelId, ownerSession.token, uploadBody(), {
    env: { UPLOAD_TOKEN_SECRET: '' },
  });
  assert.equal(emptySecret.status, 503);
  assert.equal((await readJson(emptySecret)).error.code, 'service_unavailable');

  const auditCount = await db.prepare('SELECT COUNT(*) AS n FROM audit_logs').first();
  assert.equal(auditCount.n, 0);
});

test('upload authorization enforces session, membership, private channel, bans and validation', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  const anon = await authorize(app, channelId, undefined);
  assert.equal(anon.status, 401);
  assert.equal((await readJson(anon)).error.code, 'unauthorized');

  const outsiderId = await seedAccount(db, { now: T0 });
  const outsiderSession = await seedSession(db, outsiderId, { now: T0 });
  const outsider = await authorize(app, channelId, outsiderSession.token);
  assert.equal(outsider.status, 403);
  assert.equal((await readJson(outsider)).error.code, 'forbidden');

  const privateChannelId = await seedChannel(db, serverId, { visibility: 'private' });
  // Plain server member not in the private channel -> 403; owner/admin may moderate.
  const memberId = await seedAccount(db, { now: T0 });
  const memberSession = await seedSession(db, memberId, { now: T0 });
  await addServerMember(db, serverId, memberId, 'member');
  const memberPrivate = await authorize(app, privateChannelId, memberSession.token);
  assert.equal(memberPrivate.status, 403);
  assert.equal((await readJson(memberPrivate)).error.code, 'forbidden');
  const ownerPrivate = await authorize(app, privateChannelId, ownerSession.token);
  assert.equal(ownerPrivate.status, 201);
  await addChannelMember(db, serverId, privateChannelId, memberId);
  const allowedPrivate = await authorize(app, privateChannelId, memberSession.token);
  assert.equal(allowedPrivate.status, 201);

  const bannedId = await seedAccount(db, { now: T0 });
  const bannedSession = await seedSession(db, bannedId, { now: T0 });
  await addServerMember(db, serverId, bannedId, 'member', {
    bannedUntilAt: '2027-01-01T00:00:00.000Z',
  });
  const banned = await authorize(app, channelId, bannedSession.token);
  assert.equal(banned.status, 403);

  const unknown = await authorize(app, uuidv7(), ownerSession.token);
  assert.equal(unknown.status, 404);
  assert.equal((await readJson(unknown)).error.code, 'not_found');

  const badChannel = await authorize(app, 'not-a-uuid', ownerSession.token);
  assert.equal(badChannel.status, 400);
  assert.equal((await readJson(badChannel)).error.code, 'validation_error');

  const missingKey = await authorize(app, channelId, ownerSession.token, uploadBody(), { key: null });
  assert.equal(missingKey.status, 400);
  assert.equal((await readJson(missingKey)).error.code, 'bad_request');

  const malformedKey = await authorize(app, channelId, ownerSession.token, uploadBody(), {
    key: 'not-a-uuid',
  });
  assert.equal(malformedKey.status, 400);

  const invalidBodies = [
    uploadBody({ filename: '' }),
    uploadBody({ filename: 'x'.repeat(256) }),
    uploadBody({ mimeType: 'Application/PDF' }),
    uploadBody({ mimeType: 'not-a-mime' }),
    uploadBody({ sha256Hex: 'not-hex' }),
    uploadBody({ sha256Hex: 'A'.repeat(64) }),
    uploadBody({ sizeBytes: 5_000_000_001 }),
    uploadBody({ sizeBytes: -1 }),
    uploadBody({ sizeBytes: 1.5 }),
    { ...uploadBody(), extra: 'nope' },
    { filename: 'notes.pdf' },
  ];
  for (const body of invalidBodies) {
    const res = await authorize(app, channelId, ownerSession.token, body);
    assert.equal(res.status, 400, `expected 400 for ${JSON.stringify(body)}`);
    assert.equal((await readJson(res)).error.code, 'validation_error');
  }

  // Zero-byte uploads are allowed by schema when quota permits.
  const zero = await authorize(app, channelId, ownerSession.token, uploadBody({ sizeBytes: 0 }));
  assert.equal(zero.status, 201);
  assert.ok(ownerId);
});

test('upload authorization enforces per-user server upload quota (quota_exceeded)', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerId, ownerSession } = await seedWorld(db, {
    maxUploadBytesPerUser: 1000,
  });
  const app = makeApp(db, clock);

  // 600 bytes already used, 900 bytes deleted (must not count).
  await seedAttachment(db, serverId, channelId, ownerId, { sizeBytes: 600 });
  await seedAttachment(db, serverId, channelId, ownerId, {
    sizeBytes: 900,
    status: 'deleted',
    deletedAt: T0,
  });

  const over = await authorize(app, channelId, ownerSession.token, uploadBody({ sizeBytes: 401 }));
  assert.equal(over.status, 413);
  const overBody = await readJson(over);
  assert.equal(overBody.error.code, 'quota_exceeded');
  assert.deepEqual(overBody.error.details, {
    limitBytes: 1000,
    usedBytes: 600,
    requestedBytes: 401,
  });

  const singleTooBig = await authorize(app, channelId, ownerSession.token, uploadBody({ sizeBytes: 1001 }));
  assert.equal(singleTooBig.status, 413);
  assert.equal((await readJson(singleTooBig)).error.code, 'quota_exceeded');

  const fits = await authorize(app, channelId, ownerSession.token, uploadBody({ sizeBytes: 400 }));
  assert.equal(fits.status, 201);

  // Server with a zero quota rejects every non-negative size.
  const zeroQuotaOwner = await seedAccount(db, { now: T0 });
  const zeroQuotaSession = await seedSession(db, zeroQuotaOwner, { now: T0 });
  const zeroServer = await seedServer(db, zeroQuotaOwner, { maxUploadBytesPerUser: 0 });
  const zeroChannel = await seedChannel(db, zeroServer, { name: 'zero-quota' });
  const blocked = await authorize(app, zeroChannel, zeroQuotaSession.token, uploadBody({ sizeBytes: 0 }));
  assert.equal(blocked.status, 413);
  assert.equal((await readJson(blocked)).error.code, 'quota_exceeded');
});

test('upload authorization replays the same token for the same key and rejects payload reuse', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { channelId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const key = uuidv7();
  const body = uploadBody({ sizeBytes: 1024, filename: 'clip.mp4', mimeType: 'video/mp4' });

  const first = await authorize(app, channelId, ownerSession.token, body, { key });
  assert.equal(first.status, 201);
  assert.equal(first.headers.get('Idempotency-Replayed'), null);
  const firstBody = await readJson(first);

  const replay = await authorize(app, channelId, ownerSession.token, body, { key });
  assert.equal(replay.status, 201);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), firstBody);

  // Same key + different payload -> 409 idempotency_conflict.
  const conflict = await authorize(
    app,
    channelId,
    ownerSession.token,
    uploadBody({ sizeBytes: 2048, filename: 'clip.mp4', mimeType: 'video/mp4' }),
    { key },
  );
  assert.equal(conflict.status, 409);
  assert.equal((await readJson(conflict)).error.code, 'idempotency_conflict');

  // Same payload + different key -> fresh authorization with a new token.
  const fresh = await authorize(app, channelId, ownerSession.token, body, { key: uuidv7() });
  assert.equal(fresh.status, 201);
  const freshBody = await readJson(fresh);
  assert.notEqual(freshBody.uploadToken, firstBody.uploadToken);

  // Only the first issuance was audited; replay did not mint a second token.
  const audits = await db
    .prepare("SELECT COUNT(*) AS n FROM audit_logs WHERE action = 'upload.authorization.issue'")
    .first();
  assert.equal(audits.n, 2);
});

// ---------------------------------------------------------------------------
// GET /v1/attachments/:attachmentId
// ---------------------------------------------------------------------------

test('get attachment returns contract metadata without storageKey', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const attachmentId = await seedAttachment(db, serverId, channelId, ownerId, {
    fileName: 'notes.pdf',
    mimeType: 'application/pdf',
    sizeBytes: 5_000_000_000,
    storageKey: 'host-internal/top-secret-storage-key',
  });

  const response = await makeRequest(app, 'GET', `/v1/attachments/${attachmentId}`, {
    token: ownerSession.token,
    env: ENV,
  });
  assert.equal(response.status, 200);
  const raw = await response.text();
  assert.ok(!raw.includes('storageKey'));
  assert.ok(!raw.includes('top-secret-storage-key'));

  const body = JSON.parse(raw);
  assert.deepEqual(Object.keys(body).sort(), ATTACHMENT_KEYS);
  assert.equal(body.attachmentId, attachmentId);
  assert.equal(body.serverId, serverId);
  assert.equal(body.channelId, channelId);
  assert.equal(body.uploaderId, ownerId);
  assert.equal(body.filename, 'notes.pdf');
  assert.equal(body.mimeType, 'application/pdf');
  assert.equal(body.sizeBytes, 5_000_000_000);
  assert.equal(body.sha256Hex, SHA);
  assert.equal(body.createdAt, T0);
  assert.equal(body.deletedAt, null);

  // downloadUrl carries a short-lived, host-verifiable download token bound to
  // the attachment, server/channel, uploader and requesting user.
  const downloadPrefix = `https://voice.example.com/v1/host/attachments/${attachmentId}?download_token=`;
  assert.ok(body.downloadUrl.startsWith(downloadPrefix));
  const downloadToken = body.downloadUrl.slice(downloadPrefix.length);
  const downloadParts = downloadToken.split('.');
  assert.equal(downloadParts.length, 2);
  const [tokenPayloadPart, tokenSignaturePart] = downloadParts;
  assert.equal(
    tokenSignaturePart,
    createHmac('sha256', SECRET).update(tokenPayloadPart).digest('base64url'),
  );
  const tokenPayload = JSON.parse(Buffer.from(tokenPayloadPart, 'base64url').toString('utf8'));
  assert.equal(tokenPayload.typ, 'zfvoice-download-v1');
  assert.equal(tokenPayload.attachmentId, attachmentId);
  assert.equal(tokenPayload.serverId, serverId);
  assert.equal(tokenPayload.channelId, channelId);
  assert.equal(tokenPayload.uploaderId, ownerId);
  assert.equal(tokenPayload.userId, ownerId);
  assert.equal(tokenPayload.iat, Math.floor(new Date(T0).getTime() / 1000));
  assert.equal(tokenPayload.exp, tokenPayload.iat + 300);
  assert.match(
    tokenPayload.jti,
    /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
  );
  assert.deepEqual(
    Object.keys(tokenPayload).sort(),
    ['attachmentId', 'channelId', 'exp', 'iat', 'jti', 'serverId', 'typ', 'uploaderId', 'userId'],
  );

  // The uploader is also eligible to delete, so the response carries a
  // separate delete token in a header (never inside downloadUrl).
  const deleteTokenHeader = response.headers.get('X-Attachment-Delete-Token');
  assert.ok(deleteTokenHeader && deleteTokenHeader.length > 0);
  const deleteParts = deleteTokenHeader.split('.');
  assert.equal(deleteParts.length, 2);
  const [deletePayloadPart, deleteSignaturePart] = deleteParts;
  assert.equal(
    deleteSignaturePart,
    createHmac('sha256', SECRET).update(deletePayloadPart).digest('base64url'),
  );
  const deletePayload = JSON.parse(Buffer.from(deletePayloadPart, 'base64url').toString('utf8'));
  assert.equal(deletePayload.typ, 'zfvoice-delete-v1');
  assert.equal(deletePayload.attachmentId, attachmentId);
  assert.equal(deletePayload.serverId, serverId);
  assert.equal(deletePayload.channelId, channelId);
  assert.equal(deletePayload.uploaderId, ownerId);
  assert.equal(deletePayload.userId, ownerId);
  assert.equal(deletePayload.exp - deletePayload.iat, 300);
  assert.notEqual(deletePayload.jti, tokenPayload.jti);
  assert.match(
    deletePayload.jti,
    /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
  );
  assert.deepEqual(
    Object.keys(deletePayload).sort(),
    ['attachmentId', 'channelId', 'exp', 'iat', 'jti', 'serverId', 'typ', 'uploaderId', 'userId'],
  );
  // The delete capability is never embedded in the shareable download URL.
  const downloadUrl = new URL(body.downloadUrl);
  assert.deepEqual([...downloadUrl.searchParams.keys()], ['download_token']);
  assert.equal(downloadUrl.searchParams.get('delete_token'), null);
  assert.notEqual(downloadUrl.searchParams.get('download_token'), deleteTokenHeader);
});

test('get attachment enforces membership, private channel access and existence', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  const publicAttachmentId = await seedAttachment(db, serverId, channelId, ownerId);
  const privateChannelId = await seedChannel(db, serverId, { visibility: 'private' });
  const privateAttachmentId = await seedAttachment(db, serverId, privateChannelId, ownerId);

  const get = (id, token = ownerSession.token) =>
    makeRequest(app, 'GET', `/v1/attachments/${id}`, { token, env: ENV });

  // Server member who is not in the private channel is denied.
  const memberId = await seedAccount(db, { now: T0 });
  const memberSession = await seedSession(db, memberId, { now: T0 });
  await addServerMember(db, serverId, memberId, 'member');
  assert.equal((await get(publicAttachmentId, memberSession.token)).status, 200);
  const privateDenied = await get(privateAttachmentId, memberSession.token);
  assert.equal(privateDenied.status, 403);
  assert.equal((await readJson(privateDenied)).error.code, 'forbidden');
  await addChannelMember(db, serverId, privateChannelId, memberId);
  assert.equal((await get(privateAttachmentId, memberSession.token)).status, 200);

  // Outsider (not a member of the server) is denied.
  const outsiderId = await seedAccount(db, { now: T0 });
  const outsiderSession = await seedSession(db, outsiderId, { now: T0 });
  const outsider = await get(publicAttachmentId, outsiderSession.token);
  assert.equal(outsider.status, 403);
  assert.equal((await readJson(outsider)).error.code, 'forbidden');

  // Attachment belonging to another server is denied to this server's owner.
  const otherOwnerId = await seedAccount(db, { now: T0 });
  await seedSession(db, otherOwnerId, { now: T0 });
  const otherServerId = await seedServer(db, otherOwnerId, { name: 'Other Server' });
  const otherChannelId = await seedChannel(db, otherServerId, { name: 'general' });
  const otherAttachmentId = await seedAttachment(db, otherServerId, otherChannelId, otherOwnerId);
  const crossServer = await get(otherAttachmentId, ownerSession.token);
  assert.equal(crossServer.status, 403);
  assert.equal((await readJson(crossServer)).error.code, 'forbidden');

  // Deleted attachments are not found.
  const deletedAttachmentId = await seedAttachment(db, serverId, channelId, ownerId, {
    status: 'deleted',
    deletedAt: T0,
  });
  const deleted = await get(deletedAttachmentId);
  assert.equal(deleted.status, 404);
  assert.equal((await readJson(deleted)).error.code, 'not_found');

  const missing = await get(uuidv7());
  assert.equal(missing.status, 404);
  assert.equal((await readJson(missing)).error.code, 'not_found');

  const invalid = await get('not-a-uuid');
  assert.equal(invalid.status, 400);
  assert.equal((await readJson(invalid)).error.code, 'validation_error');

  const anon = await makeRequest(app, 'GET', `/v1/attachments/${publicAttachmentId}`);
  assert.equal(anon.status, 401);
  assert.equal((await readJson(anon)).error.code, 'unauthorized');
});

test('get attachment fails closed without signing secret and binds the token to the requesting user', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const attachmentId = await seedAttachment(db, serverId, channelId, ownerId);

  for (const env of [{}, { UPLOAD_TOKEN_SECRET: '' }]) {
    const noSecret = await makeRequest(app, 'GET', `/v1/attachments/${attachmentId}`, {
      token: ownerSession.token,
      env,
    });
    assert.equal(noSecret.status, 503);
    assert.equal((await readJson(noSecret)).error.code, 'service_unavailable');
  }

  // A different authorized member receives a token whose userId is their own
  // account while uploaderId remains the attachment owner.
  const memberId = await seedAccount(db, { now: T0 });
  const memberSession = await seedSession(db, memberId, { now: T0 });
  await addServerMember(db, serverId, memberId, 'member');
  const ok = await makeRequest(app, 'GET', `/v1/attachments/${attachmentId}`, {
    token: memberSession.token,
    env: ENV,
  });
  assert.equal(ok.status, 200);
  const deleteHeader = ok.headers.get('X-Attachment-Delete-Token');
  assert.equal(deleteHeader, null, 'plain members must not receive a delete token');
  const body = await readJson(ok);
  const url = new URL(body.downloadUrl);
  const token = url.searchParams.get('download_token');
  assert.equal(url.search, `?download_token=${token}`);
  const [payloadPart, signaturePart] = token.split('.');
  assert.equal(signaturePart, createHmac('sha256', SECRET).update(payloadPart).digest('base64url'));
  const payload = JSON.parse(Buffer.from(payloadPart, 'base64url').toString('utf8'));
  assert.equal(payload.uploaderId, ownerId);
  assert.equal(payload.userId, memberId);
  assert.equal(payload.attachmentId, attachmentId);
  assert.equal(payload.exp - payload.iat, 300);
});

test('delete token header is issued only to the uploader or server owner/admin', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  const uploaderId = await seedAccount(db, { now: T0, displayName: 'Uploader Uma' });
  const uploaderSession = await seedSession(db, uploaderId, { now: T0 });
  await addServerMember(db, serverId, uploaderId, 'member');

  const memberId = await seedAccount(db, { now: T0, displayName: 'Member Max' });
  const memberSession = await seedSession(db, memberId, { now: T0 });
  await addServerMember(db, serverId, memberId, 'member');

  const adminId = await seedAccount(db, { now: T0, displayName: 'Admin Ada' });
  const adminSession = await seedSession(db, adminId, { now: T0 });
  await addServerMember(db, serverId, adminId, 'admin');

  const attachmentId = await seedAttachment(db, serverId, channelId, uploaderId);

  const get = (token) =>
    makeRequest(app, 'GET', `/v1/attachments/${attachmentId}`, { token, env: ENV });
  const decodeDeleteToken = async (response) => {
    const header = response.headers.get('X-Attachment-Delete-Token');
    assert.ok(header);
    const [payloadPart, signaturePart] = header.split('.');
    assert.equal(signaturePart, createHmac('sha256', SECRET).update(payloadPart).digest('base64url'));
    const payload = JSON.parse(Buffer.from(payloadPart, 'base64url').toString('utf8'));
    assert.equal(payload.typ, 'zfvoice-delete-v1');
    assert.equal(payload.attachmentId, attachmentId);
    assert.equal(payload.serverId, serverId);
    assert.equal(payload.channelId, channelId);
    assert.equal(payload.uploaderId, uploaderId);
    assert.equal(payload.exp - payload.iat, 300);
    return payload;
  };

  // The uploader receives a delete token bound to themselves.
  const uploaderResp = await get(uploaderSession.token);
  assert.equal(uploaderResp.status, 200);
  const uploaderPayload = await decodeDeleteToken(uploaderResp);
  assert.equal(uploaderPayload.userId, uploaderId);

  // A server owner/admin may delete any attachment in the server.
  const ownerResp = await get(ownerSession.token);
  assert.equal(ownerResp.status, 200);
  assert.equal((await decodeDeleteToken(ownerResp)).userId, ownerId);
  const adminResp = await get(adminSession.token);
  assert.equal(adminResp.status, 200);
  assert.equal((await decodeDeleteToken(adminResp)).userId, adminId);

  // A plain member can still download but gets no delete capability.
  const memberResp = await get(memberSession.token);
  assert.equal(memberResp.status, 200);
  assert.equal(memberResp.headers.get('X-Attachment-Delete-Token'), null);
  const memberBody = await readJson(memberResp);
  assert.ok(memberBody.downloadUrl.includes('download_token='));

  // A soft-deleted attachment is not found and leaks no delete token.
  await db
    .prepare("UPDATE attachment_metadata SET status = 'deleted', deleted_at = ? WHERE id = ?")
    .bind(T0, attachmentId)
    .run();
  const gone = await get(ownerSession.token);
  assert.equal(gone.status, 404);
  assert.equal(gone.headers.get('X-Attachment-Delete-Token'), null);
});

// ---------------------------------------------------------------------------
// Boundary: /v1/host/* belongs to the Go host data plane, not the Worker
// ---------------------------------------------------------------------------

test('Worker does not implement any /v1/host/* data-plane endpoint (all 404)', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { serverId, channelId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);

  const issued = await authorize(app, channelId, ownerSession.token);
  assert.equal(issued.status, 201);
  const { uploadToken } = await readJson(issued);
  const attachmentId = await seedAttachment(db, serverId, channelId, await db
    .prepare('SELECT owner_account_id FROM servers WHERE id = ?')
    .bind(serverId)
    .first()
    .then((row) => row.owner_account_id));
  const uploadSessionId = uuidv7();

  const calls = [
    ['POST', '/v1/host/uploads', { token: uploadToken, headers: { 'Idempotency-Key': uuidv7() }, body: uploadBody() }],
    ['GET', `/v1/host/uploads/${uploadSessionId}`, { token: uploadToken }],
    ['PUT', `/v1/host/uploads/${uploadSessionId}/chunks/0`, { token: uploadToken, rawBody: 'chunk' }],
    ['POST', `/v1/host/uploads/${uploadSessionId}/complete`, { token: uploadToken, headers: { 'Idempotency-Key': uuidv7() }, body: {} }],
    ['DELETE', `/v1/host/uploads/${uploadSessionId}`, { token: uploadToken }],
    ['GET', `/v1/host/attachments/${attachmentId}`, { token: ownerSession.token }],
    ['DELETE', `/v1/host/attachments/${attachmentId}`, { token: ownerSession.token }],
  ];

  for (const [method, path, options] of calls) {
    const response = await makeRequest(app, method, path, options);
    assert.equal(response.status, 404, `${method} ${path} must 404 on the Worker`);
    const body = await readJson(response);
    assert.equal(body.error.code, 'not_found');
  }
});

test('upload authorization is rate limited with 429 rate_limited', async () => {
  const db = createMemoryD1();
  const clock = createClock(T0);
  const { channelId, ownerSession } = await seedWorld(db);
  const app = makeApp(db, clock);
  const body = uploadBody({ sizeBytes: 10 });

  for (let i = 0; i < 60; i += 1) {
    const response = await authorize(app, channelId, ownerSession.token, body);
    assert.equal(response.status, 201, `request ${i} should succeed`);
  }
  const limited = await authorize(app, channelId, ownerSession.token, body);
  assert.equal(limited.status, 429);
  assert.equal((await readJson(limited)).error.code, 'rate_limited');
  assert.ok(Number(limited.headers.get('Retry-After')) >= 1);
});
