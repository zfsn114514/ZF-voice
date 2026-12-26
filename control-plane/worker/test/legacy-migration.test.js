// Tests for the legacy voice_* -> control-plane one-time compatibility
// migration (control-plane/tools/legacy-account-migration.mjs), the legacy
// PBKDF2-SHA512 verification in routes/accounts.js and the transparent
// login-time password hash upgrade.
//
// Legacy and target databases are real in-memory `node:sqlite` databases; the
// target schema is built by executing the actual migration SQL files.

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash, pbkdf2Sync } from 'node:crypto';
import { mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath } from 'node:url';

import { createApp } from '../src/app.js';
import {
  registerAccountRoutes,
  hashPassword,
  verifyPassword,
  isLegacyPasswordHash,
} from '../src/routes/accounts.js';
import { uuidv7 } from '../src/auth/tokens.js';
import { createMemoryD1, MIGRATIONS_DIR } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock } from './helpers/requests.js';
import {
  migrateLegacyAccounts,
  deriveLegacyUuidV7,
  convertLegacyPasswordRecord,
  legacyPasswordHashFormat,
  toRfc3339Ms,
  ISSUES_LIMIT,
} from '../../tools/legacy-account-migration.mjs';

const T0 = '2026-12-25T08:00:00.000Z';
const T_MIGRATE = Date.UTC(2026, 11, 25, 8, 0, 0, 0);
const OLD_CREATED = Date.UTC(2025, 0, 2, 3, 4, 5, 678);
const OLD_ISO = '2025-01-02T03:04:05.678Z';
const ID_T1 = Date.UTC(2025, 5, 1, 10, 0, 0, 250);
const ID_T2 = ID_T1 + 86_400_000;

const UUID7_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const NEW_PASSWORD_HASH_RE = /^pbkdf2-sha256\$100000\$[A-Za-z0-9_-]{22}\$[A-Za-z0-9_-]{43}$/;
const LEGACY_PASSWORD_HASH_RE = /^pbkdf2-sha512\$100000\$[0-9a-f]{32}\$[0-9a-f]{128}$/;

const DUMMY_SALT = '0123456789abcdef0123456789abcdef';
const DUMMY_HASH = 'ab'.repeat(64);
const DUMMY_RECORD = JSON.stringify({ salt: DUMMY_SALT, hash: DUMMY_HASH, iter: 100000 });

const SEED_ACCOUNT_ID = '01900000-0000-7000-8000-000000000001';
const SEED_IDENTITY_ID = '01900000-0000-7000-8000-000000000002';
const SEED_SESSION_ID = '01900000-0000-7000-8000-000000000003';

const P1 = 'correct-horse-battery';
const P2 = 'another-strong-password';

function legacyId(label) {
  return createHash('sha256').update(`legacy-test:${label}`).digest('hex').slice(0, 32);
}

function tokenHash(label) {
  return createHash('sha256').update(`legacy-token:${label}`).digest('hex');
}

const LEGACY_USERS_DDL = `
  CREATE TABLE voice_users (
    id TEXT PRIMARY KEY,
    username TEXT UNIQUE,
    display_name TEXT NOT NULL,
    avatar_ref TEXT,
    avatar_color TEXT NOT NULL,
    password_rec TEXT NOT NULL,
    role TEXT NOT NULL DEFAULT 'user',
    status TEXT NOT NULL DEFAULT 'active',
    created_at INTEGER NOT NULL,
    last_login_at INTEGER
  );
`;

const LEGACY_IDENTITIES_DDL = `
  CREATE TABLE voice_identities (
    provider TEXT,
    subject TEXT,
    user_id TEXT,
    email TEXT,
    display_name TEXT,
    created_at INTEGER,
    last_login_at INTEGER,
    PRIMARY KEY (provider, subject)
  );
`;

const LEGACY_SESSIONS_DDL = `
  CREATE TABLE voice_sessions (
    token_hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL,
    exp INTEGER NOT NULL,
    ip TEXT,
    ua TEXT,
    created_at INTEGER NOT NULL
  );
`;

function makeLegacyDb({
  file = ':memory:',
  users = [],
  identities = [],
  sessions = [],
  includeIdentities = true,
  includeSessions = true,
} = {}) {
  const db = new DatabaseSync(file);
  db.exec(LEGACY_USERS_DDL);
  if (includeIdentities) db.exec(LEGACY_IDENTITIES_DDL);
  if (includeSessions) db.exec(LEGACY_SESSIONS_DDL);

  const insertUser = db.prepare(
    `INSERT INTO voice_users
       (id, username, display_name, avatar_ref, avatar_color, password_rec,
        role, status, created_at, last_login_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  );
  for (const user of users) {
    insertUser.run(
      user.id ?? legacyId(`user:${user.username}`),
      user.username,
      user.display_name ?? 'Legacy User',
      user.avatar_ref ?? null,
      user.avatar_color ?? '#336699',
      user.password_rec ?? DUMMY_RECORD,
      user.role ?? 'user',
      user.status ?? 'active',
      user.created_at ?? OLD_CREATED,
      user.last_login_at ?? null,
    );
  }
  if (includeIdentities) {
    const insertIdentity = db.prepare(
      `INSERT INTO voice_identities
         (provider, subject, user_id, email, display_name, created_at, last_login_at)
       VALUES (?, ?, ?, ?, ?, ?, ?)`,
    );
    for (const identity of identities) {
      insertIdentity.run(
        identity.provider,
        identity.subject,
        identity.user_id,
        identity.email ?? null,
        identity.display_name ?? null,
        identity.created_at ?? OLD_CREATED,
        identity.last_login_at ?? null,
      );
    }
  }
  if (includeSessions) {
    const insertSession = db.prepare(
      `INSERT INTO voice_sessions (token_hash, user_id, exp, ip, ua, created_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
    );
    for (const session of sessions) {
      insertSession.run(
        session.token_hash,
        session.user_id,
        session.exp,
        session.ip ?? null,
        session.ua ?? null,
        session.created_at ?? OLD_CREATED,
      );
    }
  }
  return db;
}

function makeTarget(options) {
  const d1 = createMemoryD1(options);
  return { d1, sqlite: d1.sqlite };
}

function countRows(sqlite, table) {
  return sqlite.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get().n;
}

function snapshotTarget(sqlite) {
  const table = (name) =>
    sqlite
      .prepare(`SELECT * FROM ${name} ORDER BY id`)
      .all()
      .map((row) => ({ ...row }));
  return {
    accounts: table('accounts'),
    identities: table('oauth_identities'),
    sessions: table('sessions'),
  };
}

function seedTargetAccount(
  sqlite,
  {
    id = SEED_ACCOUNT_ID,
    username = 'existing_1',
    passwordHash = 'seed-password-hash',
    status = 'active',
    now = T0,
  } = {},
) {
  sqlite
    .prepare(
      `INSERT INTO accounts
         (id, username, email, display_name, password_hash, status, platform_role,
          created_at, updated_at)
       VALUES (?, ?, NULL, ?, ?, ?, 'user', ?, ?)`,
    )
    .run(id, username, 'Existing User', passwordHash, status, now, now);
  return id;
}

function legacyPasswordRecord(password, { iterations = 100000, saltHex = '00112233445566778899aabbccddeeff' } = {}) {
  const hash = pbkdf2Sync(password, Buffer.from(saltHex, 'utf8'), iterations, 64, 'sha512').toString('hex');
  return JSON.stringify({ salt: saltHex, hash, iter: iterations });
}

function makeApp(db, clock) {
  return createApp({
    db,
    now: clock.now,
    registerRoutes: (router, deps) => registerAccountRoutes(router, deps),
  });
}

function loginRequest(app, { username, password, key = uuidv7() }) {
  return makeRequest(app, 'POST', '/v1/auth/login', {
    body: { username, password },
    headers: { 'Idempotency-Key': key },
  });
}

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

test('toRfc3339Ms and deriveLegacyUuidV7 are deterministic, valid UUIDv7 and timestamp-clamped', () => {
  assert.equal(toRfc3339Ms(OLD_CREATED), OLD_ISO);
  assert.equal(toRfc3339Ms(T_MIGRATE), T0);
  assert.equal(toRfc3339Ms('not-a-number'), null);
  assert.equal(toRfc3339Ms(NaN), null);
  assert.equal(toRfc3339Ms(-1e20), null);
  assert.equal(toRfc3339Ms(253402300800000), null);

  const id = deriveLegacyUuidV7('account:user-1', OLD_CREATED);
  assert.match(id, UUID7_RE);
  assert.equal(id, deriveLegacyUuidV7('account:user-1', OLD_CREATED));
  assert.notEqual(deriveLegacyUuidV7('account:user-2', OLD_CREATED), id);
  assert.notEqual(deriveLegacyUuidV7('account:user-1', OLD_CREATED + 1), id);
  assert.notEqual(deriveLegacyUuidV7('session:user-1', OLD_CREATED), id);
  const hex = id.replaceAll('-', '');
  assert.equal(hex.slice(0, 12), OLD_CREATED.toString(16).padStart(12, '0'));
  assert.equal(hex[12], '7');
  assert.ok(['8', '9', 'a', 'b'].includes(hex[16]));

  for (const bad of [-1, -100000, NaN, Infinity, -Infinity, 'not-a-number', null, undefined]) {
    const clamped = deriveLegacyUuidV7('account:user-1', bad);
    assert.match(clamped, UUID7_RE);
    assert.equal(clamped.replaceAll('-', '').slice(0, 12), '000000000000');
  }
  assert.equal(
    deriveLegacyUuidV7('account:user-1', 0).replaceAll('-', '').slice(0, 12),
    '000000000000',
  );
  assert.equal(
    deriveLegacyUuidV7('account:user-1', Number.MAX_SAFE_INTEGER).replaceAll('-', '').slice(0, 12),
    'ffffffffffff',
  );
  assert.throws(() => deriveLegacyUuidV7('', 0), TypeError);
});

test('convertLegacyPasswordRecord converts verifiable PBKDF2-SHA512 records and flags the rest for reset', () => {
  const salt = '00112233445566778899aabbccddeeff';
  const hash = 'cd'.repeat(64);
  const ok = convertLegacyPasswordRecord(JSON.stringify({ salt, hash, iter: 100000 }));
  assert.deepEqual(ok, {
    passwordHash: `pbkdf2-sha512$100000$${salt}$${hash}`,
    requiresPasswordReset: false,
    reason: null,
  });
  assert.equal(legacyPasswordHashFormat(100000, salt, hash), ok.passwordHash);
  assert.equal(legacyPasswordHashFormat(1, salt, hash), `pbkdf2-sha512$1$${salt}$${hash}`);
  assert.equal(legacyPasswordHashFormat(120000, salt, hash), null);
  assert.equal(legacyPasswordHashFormat(100001, salt, hash), null);
  assert.equal(legacyPasswordHashFormat(0, salt, hash), null);
  assert.equal(legacyPasswordHashFormat(100000, salt.toUpperCase(), hash), null);
  assert.equal(legacyPasswordHashFormat(100000, salt, hash.toUpperCase()), null);

  const invalid = [
    [JSON.stringify({ salt, hash, iter: 120000 }), 'iterations_out_of_range'],
    [JSON.stringify({ salt, hash }), 'invalid_iterations'],
    [JSON.stringify({ salt, hash, iter: null }), 'invalid_iterations'],
    [JSON.stringify({ salt, hash, iter: '100000' }), 'invalid_iterations'],
    [JSON.stringify({ salt, hash, iter: 500.5 }), 'invalid_iterations'],
    [JSON.stringify({ salt, hash, iter: 0 }), 'iterations_out_of_range'],
    [JSON.stringify({ salt, hash, iter: 100001 }), 'iterations_out_of_range'],
    [JSON.stringify({ salt: salt.toUpperCase(), hash, iter: 100000 }), 'invalid_salt'],
    [JSON.stringify({ salt: salt.slice(1), hash, iter: 100000 }), 'invalid_salt'],
    [JSON.stringify({ salt, hash: hash.toUpperCase(), iter: 100000 }), 'invalid_hash'],
    [JSON.stringify({ salt, hash: hash.slice(2), iter: 100000 }), 'invalid_hash'],
    [JSON.stringify({ salt, hash, iter: 100000 }).slice(0, -1), 'invalid_json'],
    ['not json at all', 'invalid_json'],
    [JSON.stringify([salt, hash, 100000]), 'invalid_record'],
    [JSON.stringify(null), 'invalid_record'],
    [JSON.stringify('plain-string'), 'invalid_record'],
    ['', 'invalid_record'],
    [undefined, 'invalid_record'],
  ];
  for (const [raw, reason] of invalid) {
    const result = convertLegacyPasswordRecord(raw);
    assert.equal(result.passwordHash, null, `expected null for ${String(raw)}`);
    assert.equal(result.requiresPasswordReset, true);
    assert.equal(result.reason, reason);
    const serialized = JSON.stringify(result);
    assert.ok(!serialized.includes(salt));
    assert.ok(!serialized.includes(salt.toUpperCase()));
    assert.ok(!serialized.includes(hash));
    assert.ok(!serialized.includes(hash.toUpperCase()));
  }

  // Defensive passthrough: records already in the new pbkdf2-sha256 format stay verbatim.
  const newFormat = `pbkdf2-sha256$100000$abcdefghijklmnopqrstuv$ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefg`;
  assert.ok(NEW_PASSWORD_HASH_RE.test(newFormat));
  assert.ok(newFormat.length <= 255);
  assert.deepEqual(convertLegacyPasswordRecord(newFormat), {
    passwordHash: newFormat,
    requiresPasswordReset: false,
    reason: null,
  });
  assert.deepEqual(convertLegacyPasswordRecord(JSON.stringify(newFormat)), {
    passwordHash: newFormat,
    requiresPasswordReset: false,
    reason: null,
  });
  const badNew = convertLegacyPasswordRecord('pbkdf2-sha256$100000$short$short');
  assert.equal(badNew.passwordHash, null);
  assert.equal(badNew.requiresPasswordReset, true);
  assert.equal(badNew.reason, 'invalid_new_format');
});

// ---------------------------------------------------------------------------
// Account migration
// ---------------------------------------------------------------------------

test('migrateLegacyAccounts maps roles, statuses, timestamps and defaults; reruns are idempotent', () => {
  const { sqlite } = makeTarget();
  const users = [
    { id: legacyId('admin'), username: 'alice_99', display_name: 'Alice Admin', role: 'admin', status: 'active', last_login_at: OLD_CREATED + 1234 },
    { id: legacyId('disabled'), username: 'bob_01', display_name: 'Bob', role: 'user', status: 'disabled', created_at: OLD_CREATED + 1000 },
    { id: legacyId('banned'), username: 'carol_1', display_name: 'Carol', role: 'user', status: 'banned', created_at: OLD_CREATED + 2000 },
    { id: legacyId('display'), username: '  Dave_42  ', display_name: '  Da\u0007ve\n<D>  ', role: 'user', status: 'active', created_at: OLD_CREATED + 3000 },
    { id: legacyId('blank'), username: 'erin_1', display_name: ' \u0007\t ', role: 'user', status: 'active', created_at: OLD_CREATED + 4000 },
    { id: legacyId('long'), username: 'frank_1', display_name: 'F'.repeat(80), role: 'user', status: 'active', created_at: OLD_CREATED + 5000 },
    { id: legacyId('guest'), username: 'guest_1', display_name: 'Guest', role: 'guest', status: 'active', created_at: OLD_CREATED + 6000 },
    { id: legacyId('badname'), username: 'Bad-Name', display_name: 'Bad', role: 'user', status: 'active', created_at: OLD_CREATED + 7000 },
    { id: legacyId('badstatus'), username: 'weird_1', display_name: 'Weird', role: 'user', status: 'pending', created_at: OLD_CREATED + 8000 },
    { id: legacyId('badrole'), username: 'weird_2', display_name: 'Weird', role: 'superadmin', status: 'active', created_at: OLD_CREATED + 9000 },
  ];
  const legacy = makeLegacyDb({
    users: users.map((user) => ({
      ...user,
      avatar_ref: 'kv:legacy-avatar-key',
      avatar_color: '#ff0000',
    })),
  });

  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE, dryRun: false });
  assert.equal(report.dryRun, false);
  assert.equal(report.generatedAt, T0);
  assert.equal(report.legacy.accounts, 10);
  assert.deepEqual(report.accounts, {
    migrated: 6,
    alreadyMigrated: 0,
    skippedGuests: 1,
    conflicts: 3,
    requiresPasswordReset: 0,
  });

  const rows = sqlite
    .prepare('SELECT * FROM accounts ORDER BY username')
    .all()
    .map((row) => ({ ...row }));
  assert.equal(rows.length, 6);
  const byUsername = new Map(rows.map((row) => [row.username, row]));
  for (const username of ['alice_99', 'bob_01', 'carol_1', 'dave_42', 'erin_1', 'frank_1']) {
    assert.ok(byUsername.has(username), `missing ${username}`);
  }
  assert.equal(rows.some((row) => row.username === 'guest_1'), false);
  assert.equal(rows.some((row) => row.username === 'bad-name'), false);
  assert.equal(rows.some((row) => row.username === 'weird_1' || row.username === 'weird_2'), false);

  const admin = byUsername.get('alice_99');
  assert.equal(admin.id, deriveLegacyUuidV7(`account:${legacyId('admin')}`, OLD_CREATED));
  assert.match(admin.id, UUID7_RE);
  assert.equal(admin.platform_role, 'operator');
  assert.equal(admin.status, 'active');
  assert.equal(admin.display_name, 'Alice Admin');
  assert.equal(admin.email, null);
  assert.equal(admin.avatar_url, null);
  assert.equal(admin.avatar_storage_key, null);
  assert.equal(admin.bio, '');
  assert.equal(admin.status_message, '');
  assert.equal(admin.profile_version, 1);
  assert.equal(admin.deleted_at, null);
  assert.equal(admin.created_at, OLD_ISO);
  assert.equal(admin.updated_at, OLD_ISO);
  assert.equal(admin.password_hash, `pbkdf2-sha512$100000$${DUMMY_SALT}$${DUMMY_HASH}`);

  assert.equal(byUsername.get('bob_01').status, 'suspended');
  assert.equal(byUsername.get('bob_01').platform_role, 'user');
  assert.equal(byUsername.get('carol_1').status, 'suspended');
  assert.equal(byUsername.get('bob_01').created_at, '2025-01-02T03:04:06.678Z');

  const dave = byUsername.get('dave_42');
  assert.equal(dave.display_name, 'Dave<D>');
  assert.equal(dave.created_at, '2025-01-02T03:04:08.678Z');
  assert.equal(byUsername.get('erin_1').display_name, 'erin_1');
  assert.equal(byUsername.get('frank_1').display_name, 'F'.repeat(64));

  // Issues only carry table/legacyId/reason and never usernames, names or hashes.
  assert.equal(report.issues.length, 4);
  for (const issue of report.issues) {
    assert.deepEqual(Object.keys(issue).sort(), ['legacyId', 'reason', 'table']);
    assert.equal(issue.table, 'accounts');
    assert.match(issue.legacyId, /^[0-9a-f]{32}$/);
  }
  assert.ok(report.issues.some((issue) => issue.legacyId === legacyId('guest') && issue.reason === 'guest_account'));
  assert.ok(report.issues.some((issue) => issue.legacyId === legacyId('badname') && issue.reason === 'invalid_username'));
  assert.ok(report.issues.some((issue) => issue.legacyId === legacyId('badstatus') && issue.reason === 'unsupported_status'));
  assert.ok(report.issues.some((issue) => issue.legacyId === legacyId('badrole') && issue.reason === 'unsupported_role'));
  const reportText = JSON.stringify(report);
  for (const needle of [
    'Alice Admin', 'alice_99', 'bob_01', 'dave_42', 'Dave<D>', 'Bad-Name', 'guest_1',
    'kv:legacy-avatar-key', '#ff0000', DUMMY_SALT, DUMMY_HASH, 'pbkdf2',
  ]) {
    assert.equal(reportText.includes(needle), false, `report leaked ${needle}`);
  }

  const before = snapshotTarget(sqlite);
  const second = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE, dryRun: false });
  assert.deepEqual(second.accounts, {
    migrated: 0,
    alreadyMigrated: 6,
    skippedGuests: 1,
    conflicts: 3,
    requiresPasswordReset: 0,
  });
  assert.deepEqual(snapshotTarget(sqlite), before);
  assert.equal(countRows(sqlite, 'accounts'), 6);
});

test('username conflicts skip the legacy account without overwriting the existing target row', () => {
  const { sqlite } = makeTarget();
  seedTargetAccount(sqlite, { username: 'alice_01', passwordHash: 'seed-password-hash' });
  const seedBefore = { ...sqlite.prepare('SELECT * FROM accounts WHERE id = ?').get(SEED_ACCOUNT_ID) };

  const dupFirst = `${'0'.repeat(31)}1`;
  const dupSecond = `${'0'.repeat(31)}2`;
  const legacy = makeLegacyDb({
    users: [
      { id: legacyId('conflict-alice'), username: 'Alice_01', display_name: 'Legacy Alice', created_at: OLD_CREATED },
      { id: dupFirst, username: 'dup_user', display_name: 'Dup First', created_at: OLD_CREATED + 10 },
      { id: dupSecond, username: 'DUP_USER', display_name: 'Dup Second', created_at: OLD_CREATED + 20 },
    ],
  });

  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE });
  assert.equal(report.accounts.migrated, 1);
  assert.equal(report.accounts.alreadyMigrated, 0);
  assert.equal(report.accounts.conflicts, 2);
  assert.equal(report.accounts.skippedGuests, 0);
  assert.equal(countRows(sqlite, 'accounts'), 2);

  // Existing target account is untouched (no overwrite, no merge).
  const seedAfter = { ...sqlite.prepare('SELECT * FROM accounts WHERE id = ?').get(SEED_ACCOUNT_ID) };
  assert.deepEqual(seedAfter, seedBefore);
  assert.equal(seedAfter.password_hash, 'seed-password-hash');
  assert.equal(seedAfter.display_name, 'Existing User');

  // The first duplicate in deterministic id order wins; the second is a conflict.
  const inserted = sqlite
    .prepare('SELECT * FROM accounts WHERE id = ?')
    .get(deriveLegacyUuidV7(`account:${dupFirst}`, OLD_CREATED + 10));
  assert.ok(inserted);
  assert.equal(inserted.username, 'dup_user');
  assert.equal(
    sqlite.prepare('SELECT id FROM accounts WHERE id = ?').get(deriveLegacyUuidV7(`account:${dupSecond}`, OLD_CREATED + 20)),
    undefined,
  );
  assert.equal(report.issues.filter((issue) => issue.reason === 'username_taken').length, 2);

  const reportText = JSON.stringify(report);
  for (const needle of ['alice_01', 'Alice_01', 'dup_user', 'DUP_USER', 'Legacy Alice', 'Dup First', 'Dup Second', 'seed-password-hash']) {
    assert.equal(reportText.includes(needle), false, `report leaked ${needle}`);
  }
});

test('password migration keeps verifiable hashes, flags resets and never leaks hash material', () => {
  const { sqlite } = makeTarget();
  const validSalt = '0f1e2d3c4b5a69788796a5b4c3d2e1f0';
  const validHash = '1234567890abcdef'.repeat(8);
  const legacy = makeLegacyDb({
    users: [
      { id: legacyId('pw-valid'), username: 'valid_pw', password_rec: JSON.stringify({ salt: validSalt, hash: validHash, iter: 100000 }) },
      { id: legacyId('pw-120k'), username: 'slow_pw', password_rec: JSON.stringify({ salt: validSalt, hash: validHash, iter: 120000 }) },
      { id: legacyId('pw-noiter'), username: 'noiter_pw', password_rec: JSON.stringify({ salt: validSalt, hash: validHash }) },
      { id: legacyId('pw-badjson'), username: 'badjson_pw', password_rec: '{not-json' },
      { id: legacyId('pw-badsalt'), username: 'badsalt_pw', password_rec: JSON.stringify({ salt: validSalt.toUpperCase(), hash: validHash, iter: 100000 }) },
      { id: legacyId('pw-badhash'), username: 'badhash_pw', password_rec: JSON.stringify({ salt: validSalt, hash: validHash.slice(1), iter: 100000 }) },
    ],
  });

  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE });
  assert.equal(report.accounts.migrated, 6);
  assert.equal(report.accounts.requiresPasswordReset, 5);
  assert.equal(report.accounts.conflicts, 0);

  const rows = sqlite
    .prepare('SELECT username, password_hash FROM accounts')
    .all()
    .map((row) => ({ ...row }));
  const byUsername = new Map(rows.map((row) => [row.username, row.password_hash]));
  assert.equal(byUsername.get('valid_pw'), `pbkdf2-sha512$100000$${validSalt}$${validHash}`);
  for (const username of ['slow_pw', 'noiter_pw', 'badjson_pw', 'badsalt_pw', 'badhash_pw']) {
    assert.equal(byUsername.get(username), null, `${username} must require a password reset`);
  }

  const resetIssues = report.issues.filter((issue) => issue.reason.startsWith('requires_password_reset:'));
  assert.equal(resetIssues.length, 5);
  assert.ok(resetIssues.some((issue) => issue.reason === 'requires_password_reset:iterations_out_of_range'));
  assert.ok(resetIssues.some((issue) => issue.reason === 'requires_password_reset:invalid_iterations'));
  assert.ok(resetIssues.some((issue) => issue.reason === 'requires_password_reset:invalid_json'));
  assert.ok(resetIssues.some((issue) => issue.reason === 'requires_password_reset:invalid_salt'));
  assert.ok(resetIssues.some((issue) => issue.reason === 'requires_password_reset:invalid_hash'));

  const reportText = JSON.stringify(report);
  for (const needle of [
    validSalt, validSalt.toUpperCase(), validHash, validHash.toUpperCase(),
    '{not-json', 'not-json', 'slow_pw', 'noiter_pw', 'badjson_pw', 'badsalt_pw', 'badhash_pw', 'pbkdf2',
  ]) {
    assert.equal(reportText.includes(needle), false, `report leaked ${needle}`);
  }
});

// ---------------------------------------------------------------------------
// Identity migration
// ---------------------------------------------------------------------------

test('migrateLegacyAccounts migrates supported OAuth identities and skips conflicts, orphans and guests', () => {
  const { sqlite } = makeTarget();
  seedTargetAccount(sqlite, { username: 'existing_1' });
  sqlite
    .prepare(
      `INSERT INTO oauth_identities (id, account_id, provider, provider_subject, created_at, linked_at)
       VALUES (?, ?, 'github', 'taken-sub', ?, ?)`,
    )
    .run(SEED_IDENTITY_ID, SEED_ACCOUNT_ID, T0, T0);

  const alice = legacyId('id-alice');
  const bob = legacyId('id-bob');
  const guest = legacyId('id-guest');
  const legacy = makeLegacyDb({
    users: [
      { id: alice, username: 'alice_01', created_at: OLD_CREATED },
      { id: bob, username: 'bob_01', created_at: OLD_CREATED },
      { id: guest, username: 'guest_1', role: 'guest', created_at: OLD_CREATED },
    ],
    identities: [
      { provider: 'github', subject: '12345', user_id: alice, email: 'secret@example.com', display_name: 'Secret Name', created_at: ID_T1, last_login_at: ID_T2 },
      { provider: 'google', subject: '  sub-1  ', user_id: bob, created_at: ID_T1, last_login_at: null },
      { provider: 'google', subject: 'sub-2', user_id: bob, created_at: ID_T1 },
      { provider: 'steam', subject: '76561198000000000', user_id: alice, created_at: ID_T2, last_login_at: ID_T1 },
      { provider: 'discord', subject: 'discord-1', user_id: alice, created_at: ID_T1 },
      { provider: 'github', subject: 'orphan-sub', user_id: legacyId('missing-user'), created_at: ID_T1 },
      { provider: 'github', subject: 'guest-sub', user_id: guest, created_at: ID_T1 },
      { provider: 'github', subject: 'taken-sub', user_id: alice, created_at: ID_T1 },
      { provider: 'github', subject: '   ', user_id: alice, created_at: ID_T1 },
      { provider: 'steam', subject: 'bad-time', user_id: alice, created_at: 'not-a-time' },
    ],
  });

  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE });
  assert.equal(report.accounts.migrated, 2);
  assert.equal(report.accounts.skippedGuests, 1);
  assert.equal(report.legacy.identities, 10);
  assert.equal(report.identities.migrated, 3);
  assert.equal(report.identities.alreadyMigrated, 0);
  assert.equal(report.identities.conflicts, 2);
  assert.equal(report.identities.skippedUnknownProvider, 1);
  assert.equal(report.identities.skippedMissingAccount, 1);
  assert.equal(report.identities.skippedGuest, 1);
  assert.equal(report.identities.skippedInvalid, 2);

  const rows = sqlite
    .prepare('SELECT * FROM oauth_identities ORDER BY provider, provider_subject')
    .all()
    .map((row) => ({ ...row }));
  assert.equal(rows.length, 4);
  const aliceAccountId = deriveLegacyUuidV7(`account:${alice}`, OLD_CREATED);

  const github = rows.find((row) => row.provider === 'github' && row.provider_subject === '12345');
  assert.ok(github);
  assert.equal(github.id, deriveLegacyUuidV7('identity:github:12345', ID_T1));
  assert.equal(github.account_id, aliceAccountId);
  assert.equal(github.created_at, toRfc3339Ms(ID_T1));
  assert.equal(github.linked_at, toRfc3339Ms(ID_T2));

  const google = rows.find((row) => row.provider === 'google' && row.provider_subject === 'sub-1');
  assert.ok(google, 'subject must be trimmed');
  assert.equal(google.account_id, deriveLegacyUuidV7(`account:${bob}`, OLD_CREATED));
  assert.equal(google.linked_at, google.created_at, 'missing last_login_at falls back to created_at');

  const steam = rows.find((row) => row.provider === 'steam');
  assert.ok(steam);
  assert.equal(steam.provider_subject, '76561198000000000');
  assert.equal(steam.created_at, toRfc3339Ms(ID_T2));
  assert.equal(steam.linked_at, steam.created_at, 'last_login_at earlier than created_at must not be used');

  const seed = rows.find((row) => row.id === SEED_IDENTITY_ID);
  assert.equal(seed.account_id, SEED_ACCOUNT_ID, 'pre-existing identity must not be overwritten or merged');
  assert.equal(seed.provider_subject, 'taken-sub');

  const identityIssues = report.issues.filter((issue) => issue.table === 'oauth_identities');
  for (const issue of report.issues) {
    assert.deepEqual(Object.keys(issue).sort(), ['legacyId', 'reason', 'table']);
    assert.ok(['accounts', 'oauth_identities'].includes(issue.table));
  }
  for (const issue of identityIssues) {
    assert.match(issue.legacyId, UUID7_RE);
  }
  const reasons = identityIssues.map((issue) => issue.reason);
  for (const reason of ['account_provider_conflict', 'identity_subject_conflict', 'unsupported_provider', 'missing_account', 'guest_account', 'invalid_subject', 'invalid_created_at']) {
    assert.ok(reasons.includes(reason), `missing issue reason ${reason}`);
  }
  const reportText = JSON.stringify(report);
  for (const needle of [
    'secret@example.com', 'Secret Name', 'taken-sub', 'orphan-sub', 'guest-sub',
    'discord-1', 'sub-1', 'sub-2', '76561198000000000', 'not-a-time', 'bad-time', '12345',
  ]) {
    assert.equal(reportText.includes(needle), false, `report leaked ${needle}`);
  }

  const before = snapshotTarget(sqlite);
  const second = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE });
  assert.equal(second.accounts.migrated, 0);
  assert.equal(second.accounts.alreadyMigrated, 2);
  assert.equal(second.identities.migrated, 0);
  assert.equal(second.identities.alreadyMigrated, 3);
  assert.equal(second.identities.conflicts, 2);
  assert.equal(second.identities.skippedUnknownProvider, 1);
  assert.equal(second.identities.skippedMissingAccount, 1);
  assert.equal(second.identities.skippedGuest, 1);
  assert.equal(second.identities.skippedInvalid, 2);
  assert.deepEqual(snapshotTarget(sqlite), before);
});

// ---------------------------------------------------------------------------
// Session migration
// ---------------------------------------------------------------------------

test('migrateLegacyAccounts migrates only unexpired sessions of migrated non-guest accounts', () => {
  const { sqlite } = makeTarget();
  seedTargetAccount(sqlite, { username: 'existing_1' });
  const existingToken = tokenHash('existing');
  sqlite
    .prepare(
      `INSERT INTO sessions (id, account_id, token_hash, remember_me, created_at, expires_at, last_seen_at)
       VALUES (?, ?, ?, 0, ?, ?, ?)`,
    )
    .run(SEED_SESSION_ID, SEED_ACCOUNT_ID, existingToken, T0, '2026-12-26T08:00:00.000Z', T0);

  const alice = legacyId('sess-alice');
  const guest = legacyId('sess-guest');
  const legacy = makeLegacyDb({
    users: [
      { id: alice, username: 'alice_01', created_at: OLD_CREATED },
      { id: guest, username: 'guest_1', role: 'guest', created_at: OLD_CREATED },
    ],
    sessions: [
      { token_hash: tokenHash('live'), user_id: alice, exp: T_MIGRATE + 3_600_000, created_at: T_MIGRATE - 3_600_000, ip: '203.0.113.9', ua: 'SecretAgent/1.0' },
      { token_hash: tokenHash('expired-eq'), user_id: alice, exp: T_MIGRATE, created_at: T_MIGRATE - 1000 },
      { token_hash: tokenHash('expired-past'), user_id: alice, exp: T_MIGRATE - 1, created_at: T_MIGRATE - 2000 },
      { token_hash: tokenHash('guest-live'), user_id: guest, exp: T_MIGRATE + 3_600_000, created_at: T_MIGRATE - 1000 },
      { token_hash: tokenHash('orphan'), user_id: legacyId('nobody'), exp: T_MIGRATE + 3_600_000, created_at: T_MIGRATE - 1000 },
      { token_hash: 'not-a-token-hash', user_id: alice, exp: T_MIGRATE + 3_600_000, created_at: T_MIGRATE - 1000 },
      { token_hash: tokenHash('uppercase').toUpperCase(), user_id: alice, exp: T_MIGRATE + 3_600_000, created_at: T_MIGRATE - 1000 },
      { token_hash: tokenHash('bad-order'), user_id: alice, exp: T_MIGRATE + 1000, created_at: T_MIGRATE + 1000 },
      { token_hash: tokenHash('bad-created'), user_id: alice, exp: T_MIGRATE + 1000, created_at: 'garbage' },
      { token_hash: tokenHash('bad-exp'), user_id: alice, exp: 'later', created_at: T_MIGRATE - 1000 },
      { token_hash: existingToken, user_id: alice, exp: T_MIGRATE + 5_000_000, created_at: T_MIGRATE - 500 },
    ],
  });

  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE });
  assert.equal(report.accounts.migrated, 1);
  assert.equal(report.accounts.skippedGuests, 1);
  assert.equal(report.legacy.sessions, 11);
  assert.equal(report.sessions.migrated, 1);
  assert.equal(report.sessions.alreadyMigrated, 1);
  assert.equal(report.sessions.skippedExpired, 2);
  assert.equal(report.sessions.skippedGuest, 1);
  assert.equal(report.sessions.skippedMissingAccount, 1);
  assert.equal(report.sessions.skippedInvalid, 5);
  assert.equal(report.sessions.conflicts, 0);
  assert.equal(countRows(sqlite, 'sessions'), 2);

  const liveToken = tokenHash('live');
  const live = { ...sqlite.prepare('SELECT * FROM sessions WHERE token_hash = ?').get(liveToken) };
  assert.equal(live.id, deriveLegacyUuidV7(`session:${liveToken}`, T_MIGRATE - 3_600_000));
  assert.notEqual(live.id, SEED_SESSION_ID);
  assert.match(live.id, UUID7_RE);
  assert.equal(live.account_id, deriveLegacyUuidV7(`account:${alice}`, OLD_CREATED));
  assert.equal(live.remember_me, 0);
  assert.equal(live.created_at, '2026-12-25T07:00:00.000Z');
  assert.equal(live.expires_at, '2026-12-25T09:00:00.000Z');
  assert.equal(live.last_seen_at, live.created_at);
  assert.equal(live.revoked_at, null);
  assert.equal(live.revoked_reason, null);

  const existing = { ...sqlite.prepare('SELECT * FROM sessions WHERE token_hash = ?').get(existingToken) };
  assert.equal(existing.id, SEED_SESSION_ID);
  assert.equal(existing.account_id, SEED_ACCOUNT_ID);

  const sessionIssues = report.issues.filter((issue) => issue.table === 'sessions');
  for (const issue of report.issues) {
    assert.deepEqual(Object.keys(issue).sort(), ['legacyId', 'reason', 'table']);
    assert.ok(['accounts', 'sessions'].includes(issue.table));
  }
  for (const issue of sessionIssues) {
    assert.match(issue.legacyId, UUID7_RE);
  }
  assert.equal(sessionIssues.filter((issue) => issue.reason === 'invalid_token_hash').length, 2);
  assert.ok(sessionIssues.some((issue) => issue.reason === 'expires_before_created'));
  const reportText = JSON.stringify(report);
  for (const needle of [
    '203.0.113.9', 'SecretAgent/1.0', liveToken, existingToken,
    tokenHash('orphan'), tokenHash('guest-live'), 'not-a-token-hash',
  ]) {
    assert.equal(reportText.includes(needle), false, `report leaked ${needle}`);
  }

  // Rerun at the same time: nothing new, only already-migrated/previously-skipped counts.
  const before = snapshotTarget(sqlite);
  const second = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE });
  assert.equal(second.sessions.migrated, 0);
  assert.equal(second.sessions.alreadyMigrated, 2);
  assert.equal(second.sessions.skippedExpired, 2);
  assert.equal(second.sessions.skippedGuest, 1);
  assert.equal(second.sessions.skippedMissingAccount, 1);
  assert.equal(second.sessions.skippedInvalid, 5);
  assert.deepEqual(snapshotTarget(sqlite), before);

  // Even after the migrated session expires, the rerun reports it as already migrated.
  const later = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE + 4_000_000 });
  assert.equal(later.sessions.migrated, 0);
  assert.equal(later.sessions.alreadyMigrated, 2);
  assert.equal(countRows(sqlite, 'sessions'), 2);
  assert.deepEqual(snapshotTarget(sqlite), before);
});

// ---------------------------------------------------------------------------
// Dry run, schema checks, rollback and report limits
// ---------------------------------------------------------------------------

test('dryRun reports the same plan without persisting any change', () => {
  const { sqlite } = makeTarget();
  seedTargetAccount(sqlite, { username: 'existing_1' });
  const alice = legacyId('dry-alice');
  const legacy = makeLegacyDb({
    users: [
      { id: alice, username: 'alice_01', created_at: OLD_CREATED },
      { id: legacyId('dry-bob'), username: 'bob_01', status: 'disabled', created_at: OLD_CREATED },
      { id: legacyId('dry-guest'), username: 'guest_1', role: 'guest', created_at: OLD_CREATED },
    ],
    identities: [
      { provider: 'github', subject: 'dry-sub', user_id: alice, created_at: ID_T1 },
    ],
    sessions: [
      { token_hash: tokenHash('dry-live'), user_id: alice, exp: T_MIGRATE + 3_600_000, created_at: T_MIGRATE - 1000 },
      { token_hash: tokenHash('dry-expired'), user_id: alice, exp: T_MIGRATE - 1, created_at: T_MIGRATE - 2000 },
    ],
  });

  const before = snapshotTarget(sqlite);
  const dry = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE, dryRun: true });
  assert.equal(dry.dryRun, true);
  assert.equal(dry.accounts.migrated, 2);
  assert.equal(dry.accounts.skippedGuests, 1);
  assert.equal(dry.accounts.conflicts, 0);
  assert.equal(dry.identities.migrated, 1);
  assert.equal(dry.sessions.migrated, 1);
  assert.equal(dry.sessions.skippedExpired, 1);
  assert.deepEqual(snapshotTarget(sqlite), before);
  assert.equal(countRows(sqlite, 'accounts'), 1);
  assert.equal(countRows(sqlite, 'oauth_identities'), 0);
  assert.equal(countRows(sqlite, 'sessions'), 0);

  const real = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE, dryRun: false });
  const strip = ({ dryRun, ...rest }) => rest;
  assert.deepEqual(strip(real), strip(dry));
  assert.equal(countRows(sqlite, 'accounts'), 3);
  assert.equal(countRows(sqlite, 'oauth_identities'), 1);
  assert.equal(countRows(sqlite, 'sessions'), 1);
});

test('migration refuses uninitialized targets and incomplete migrations without writing', () => {
  const legacy = makeLegacyDb({ users: [{ id: legacyId('schema-user'), username: 'alice_01' }] });

  for (const upToVersion of [4, 3, 0]) {
    if (upToVersion === 0) {
      const raw = new DatabaseSync(':memory:');
      assert.throws(
        () => migrateLegacyAccounts({ legacyDb: legacy, targetDb: raw, now: T_MIGRATE }),
        (error) => {
          assert.match(error.message, /schema_migrations|missing/i);
          assert.ok(!error.message.includes(DUMMY_SALT));
          assert.ok(!error.message.includes(DUMMY_HASH));
          return true;
        },
      );
      assert.equal(
        raw.prepare("SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table'").get().n,
        0,
      );
      raw.close();
      continue;
    }
    const d1 = createMemoryD1({ upToVersion });
    const target = d1.sqlite;
    assert.throws(
      () => migrateLegacyAccounts({ legacyDb: legacy, targetDb: target, now: T_MIGRATE }),
      (error) => {
        assert.match(error.message, /missing required migrations/);
        assert.ok(!error.message.includes(DUMMY_SALT));
        return true;
      },
    );
    assert.equal(countRows(target, 'accounts'), 0);
    assert.equal(countRows(target, 'schema_migrations'), upToVersion);
    d1.close();
  }

  // A legacy database without voice_users is rejected before any write too.
  const { sqlite } = makeTarget();
  const emptyLegacy = new DatabaseSync(':memory:');
  assert.throws(
    () => migrateLegacyAccounts({ legacyDb: emptyLegacy, targetDb: sqlite, now: T_MIGRATE }),
    /voice_users/,
  );
  assert.equal(countRows(sqlite, 'accounts'), 0);
  emptyLegacy.close();
});

test('legacy databases without voice_identities/voice_sessions tables migrate accounts only', () => {
  const { sqlite } = makeTarget();
  const legacy = makeLegacyDb({
    users: [{ id: legacyId('only-users'), username: 'alice_01' }],
    includeIdentities: false,
    includeSessions: false,
  });
  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE });
  assert.equal(report.accounts.migrated, 1);
  assert.equal(report.legacy.identities, 0);
  assert.equal(report.legacy.sessions, 0);
  assert.equal(report.identities.migrated, 0);
  assert.equal(report.sessions.migrated, 0);
  assert.equal(countRows(sqlite, 'accounts'), 1);
});

test('a mid-migration SQL failure rolls back everything and the error is redacted', () => {
  const { sqlite } = makeTarget();
  const alice = legacyId('rollback-alice');
  const badToken = tokenHash('trigger');
  const goodToken = tokenHash('good');
  const legacy = makeLegacyDb({
    users: [{ id: alice, username: 'alice_01', created_at: OLD_CREATED }],
    identities: [{ provider: 'github', subject: 'rollback-sub', user_id: alice, created_at: OLD_CREATED }],
    sessions: [
      { token_hash: goodToken, user_id: alice, exp: T_MIGRATE + 100_000, created_at: T_MIGRATE - 1000 },
      { token_hash: badToken, user_id: alice, exp: T_MIGRATE + 100_000, created_at: T_MIGRATE - 1000 },
    ],
  });
  sqlite.exec(
    `CREATE TRIGGER fail_session_insert BEFORE INSERT ON sessions
       WHEN NEW.token_hash = '${badToken}'
       BEGIN SELECT RAISE(ABORT, 'forced session failure'); END`,
  );

  assert.throws(
    () => migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE }),
    (error) => {
      assert.match(error.message, /forced session failure|rolled back/i);
      assert.ok(!error.message.includes(badToken));
      assert.ok(!error.message.includes(goodToken));
      assert.ok(!error.message.includes(DUMMY_SALT));
      assert.ok(!error.message.includes(DUMMY_HASH));
      assert.ok(!error.message.includes('alice_01'));
      return true;
    },
  );
  assert.equal(countRows(sqlite, 'accounts'), 0);
  assert.equal(countRows(sqlite, 'oauth_identities'), 0);
  assert.equal(countRows(sqlite, 'sessions'), 0);

  sqlite.exec('DROP TRIGGER fail_session_insert');
  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: T_MIGRATE });
  assert.equal(report.accounts.migrated, 1);
  assert.equal(report.identities.migrated, 1);
  assert.equal(report.sessions.migrated, 2);
});

test('issues list is capped while skip counters stay complete', () => {
  const users = Array.from({ length: 130 }, (_, index) => ({
    id: legacyId(`guest-${index}`),
    username: `guest_${String(index).padStart(3, '0')}`,
    display_name: 'Guest',
    role: 'guest',
  }));
  const { sqlite } = makeTarget();
  const report = migrateLegacyAccounts({
    legacyDb: makeLegacyDb({ users }),
    targetDb: sqlite,
    now: T_MIGRATE,
  });
  assert.equal(report.accounts.skippedGuests, 130);
  assert.equal(report.accounts.migrated, 0);
  assert.equal(report.issues.length, ISSUES_LIMIT);
  assert.equal(report.issuesTruncated, 130 - ISSUES_LIMIT);
  assert.equal(countRows(sqlite, 'accounts'), 0);
  for (const issue of report.issues) {
    assert.deepEqual(Object.keys(issue).sort(), ['legacyId', 'reason', 'table']);
  }
});

// ---------------------------------------------------------------------------
// Password verification + login integration
// ---------------------------------------------------------------------------

test('verifyPassword accepts strictly formatted PBKDF2-SHA512 legacy hashes and fails closed otherwise', async () => {
  const saltHex = '00112233445566778899aabbccddeeff';
  const hashHex = pbkdf2Sync(P1, Buffer.from(saltHex, 'utf8'), 100000, 64, 'sha512').toString('hex');
  const legacyHash = `pbkdf2-sha512$100000$${saltHex}$${hashHex}`;
  assert.equal(isLegacyPasswordHash(legacyHash), true);
  assert.equal(await verifyPassword(P1, legacyHash), true);
  assert.equal(await verifyPassword(P2, legacyHash), false);
  assert.equal(await verifyPassword('', legacyHash), false);

  // Lowest verifiable iteration count (salt is fed as ASCII text, not hex-decoded).
  const lowHash = pbkdf2Sync(P1, Buffer.from(saltHex, 'utf8'), 1, 64, 'sha512').toString('hex');
  const lowLegacy = `pbkdf2-sha512$1$${saltHex}$${lowHash}`;
  assert.equal(isLegacyPasswordHash(lowLegacy), true);
  assert.equal(await verifyPassword(P1, lowLegacy), true);
  assert.equal(await verifyPassword(P1, `pbkdf2-sha512$1$${saltHex}$${hashHex}`), false);

  const invalid = [
    `pbkdf2-sha512$120000$${saltHex}$${hashHex}`,
    `pbkdf2-sha512$100001$${saltHex}$${hashHex}`,
    `pbkdf2-sha512$0$${saltHex}$${hashHex}`,
    `pbkdf2-sha512$0100000$${saltHex}$${hashHex}`,
    `pbkdf2-sha512$100000$${saltHex.toUpperCase()}$${hashHex}`,
    `pbkdf2-sha512$100000$${saltHex}$${hashHex.toUpperCase()}`,
    `pbkdf2-sha512$100000$${saltHex.slice(1)}$${hashHex}`,
    `pbkdf2-sha512$100000$${saltHex}$${hashHex.slice(1)}`,
    `pbkdf2-sha512$100000$${saltHex}$${`g${hashHex.slice(1)}`}`,
    `pbkdf2-sha512$100000$${saltHex}$${hashHex}$extra`,
    `pbkdf2-sha512$100000$${saltHex}`,
    'pbkdf2-sha512$100000$$',
    'pbkdf2-sha512$abcdef$' + `${saltHex}$${hashHex}`,
  ];
  for (const bad of invalid) {
    assert.equal(isLegacyPasswordHash(bad), false, bad);
    assert.equal(await verifyPassword(P1, bad), false, bad);
  }
  assert.equal(isLegacyPasswordHash(null), false);
  assert.equal(isLegacyPasswordHash(undefined), false);
  assert.equal(isLegacyPasswordHash(''), false);
  assert.equal(isLegacyPasswordHash('pbkdf2-sha256$100000$abc$def'), false);

  // Existing pbkdf2-sha256 behaviour is unchanged.
  const modern = await hashPassword(P1);
  assert.match(modern, NEW_PASSWORD_HASH_RE);
  assert.equal(isLegacyPasswordHash(modern), false);
  assert.equal(await verifyPassword(P1, modern), true);
  assert.equal(await verifyPassword(P2, modern), false);
  assert.equal(await verifyPassword(P1, null), false);
});

test('migrated legacy accounts log in with PBKDF2-SHA512 and transparently upgrade to PBKDF2-SHA256', async () => {
  const { d1, sqlite } = makeTarget();
  const clock = createClock(T0);
  const alice = legacyId('login-alice');
  const legacy = makeLegacyDb({
    users: [
      {
        id: alice,
        username: 'alice_01',
        display_name: 'Alice Legacy',
        password_rec: legacyPasswordRecord(P1),
        created_at: OLD_CREATED,
      },
    ],
  });
  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: clock.now() });
  assert.equal(report.accounts.migrated, 1);
  assert.equal(report.accounts.requiresPasswordReset, 0);

  const app = makeApp(d1, clock);
  const accountId = deriveLegacyUuidV7(`account:${alice}`, OLD_CREATED);
  const before = { ...sqlite.prepare('SELECT * FROM accounts WHERE id = ?').get(accountId) };
  assert.match(before.password_hash, LEGACY_PASSWORD_HASH_RE);
  assert.equal(before.created_at, OLD_ISO);
  assert.equal(before.updated_at, OLD_ISO);

  const loginKey = uuidv7();
  const response = await loginRequest(app, { username: 'alice_01', password: P1, key: loginKey });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('Idempotency-Replayed'), null);
  const body = await readJson(response);
  assert.deepEqual(Object.keys(body).sort(), ['session', 'sessionToken', 'token', 'user']);
  assert.equal(body.user.userId, accountId);
  assert.equal(body.user.username, 'alice_01');
  assert.equal(body.user.displayName, 'Alice Legacy');
  assert.equal(body.user.avatarUrl, null);
  assert.equal(body.user.createdAt, OLD_ISO);
  assert.equal(body.user.updatedAt, T0);
  assert.equal(body.session.userId, accountId);
  assert.equal(body.session.createdAt, T0);
  assert.equal(body.session.lastSeenAt, T0);
  assert.equal(body.session.expiresAt, '2026-12-26T08:00:00.000Z');
  const responseText = JSON.stringify(body);
  assert.ok(!responseText.includes('pbkdf2'));
  assert.ok(!responseText.includes(P1));

  // Transparent upgrade to the current pbkdf2-sha256 format.
  const after = { ...sqlite.prepare('SELECT * FROM accounts WHERE id = ?').get(accountId) };
  assert.match(after.password_hash, NEW_PASSWORD_HASH_RE);
  assert.notEqual(after.password_hash, before.password_hash);
  assert.equal(after.created_at, OLD_ISO);
  assert.equal(after.updated_at, T0);
  const auditText = JSON.stringify(
    sqlite.prepare('SELECT * FROM audit_logs').all().map((row) => ({ ...row })),
  );
  assert.ok(!auditText.includes('pbkdf2'));
  assert.ok(!auditText.includes(P1));
  assert.ok(!auditText.includes(before.password_hash));

  // Idempotent replay returns the stored response, re-hashes nothing and adds no session.
  const sessionsAfterFirst = countRows(sqlite, 'sessions');
  const replay = await loginRequest(app, { username: 'alice_01', password: P1, key: loginKey });
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), body);
  assert.deepEqual({ ...sqlite.prepare('SELECT * FROM accounts WHERE id = ?').get(accountId) }, after);
  assert.equal(countRows(sqlite, 'sessions'), sessionsAfterFirst);

  // A subsequent login verifies against the upgraded pbkdf2-sha256 hash.
  const second = await loginRequest(app, { username: 'alice_01', password: P1 });
  assert.equal(second.status, 200);
  const secondBody = await readJson(second);
  assert.equal(secondBody.user.userId, accountId);
  assert.notEqual(secondBody.session.sessionId, body.session.sessionId);
  const afterSecond = { ...sqlite.prepare('SELECT password_hash, updated_at FROM accounts WHERE id = ?').get(accountId) };
  assert.equal(afterSecond.password_hash, after.password_hash);
  assert.equal(afterSecond.updated_at, after.updated_at);

  // Wrong password after the upgrade is rejected without touching the stored hash.
  const wrong = await loginRequest(app, { username: 'alice_01', password: P2 });
  assert.equal(wrong.status, 401);
  assert.equal((await readJson(wrong)).error.code, 'unauthorized');
  assert.equal(
    sqlite.prepare('SELECT password_hash FROM accounts WHERE id = ?').get(accountId).password_hash,
    after.password_hash,
  );
});

test('migrated accounts requiring a password reset cannot log in and stay NULL', async () => {
  const { d1, sqlite } = makeTarget();
  const clock = createClock(T0);
  const saltHex = 'fedcba9876543210fedcba9876543210';
  const slowHash = pbkdf2Sync(P1, Buffer.from(saltHex, 'utf8'), 120000, 64, 'sha512').toString('hex');
  const noIterRecord = JSON.stringify({ salt: saltHex, hash: slowHash });
  const slow = legacyId('reset-slow');
  const noIter = legacyId('reset-noiter');
  const legacy = makeLegacyDb({
    users: [
      { id: slow, username: 'slow_legacy', password_rec: legacyPasswordRecord(P1, { iterations: 120000, saltHex }), created_at: OLD_CREATED },
      { id: noIter, username: 'noiter_legacy', password_rec: noIterRecord, created_at: OLD_CREATED + 1 },
    ],
  });
  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: clock.now() });
  assert.equal(report.accounts.migrated, 2);
  assert.equal(report.accounts.requiresPasswordReset, 2);

  const app = makeApp(d1, clock);
  for (const username of ['slow_legacy', 'noiter_legacy']) {
    const response = await loginRequest(app, { username, password: P1 });
    assert.equal(response.status, 401, `${username} must not be able to log in`);
    assert.equal((await readJson(response)).error.code, 'unauthorized');
  }
  assert.equal(countRows(sqlite, 'sessions'), 0);
  for (const [legacyKey, createdMs] of [
    [slow, OLD_CREATED],
    [noIter, OLD_CREATED + 1],
  ]) {
    const row = { ...sqlite.prepare('SELECT * FROM accounts WHERE id = ?').get(deriveLegacyUuidV7(`account:${legacyKey}`, createdMs)) };
    assert.equal(row.password_hash, null);
    assert.equal(row.updated_at, toRfc3339Ms(createdMs), 'failed logins must not touch updated_at');
  }
});

test('disabled legacy accounts become suspended, cannot log in and are not re-hashed', async () => {
  const { d1, sqlite } = makeTarget();
  const clock = createClock(T0);
  const disabled = legacyId('disabled-legacy');
  const legacy = makeLegacyDb({
    users: [
      {
        id: disabled,
        username: 'disabled_legacy',
        status: 'disabled',
        password_rec: legacyPasswordRecord(P1),
        created_at: OLD_CREATED,
      },
    ],
  });
  const report = migrateLegacyAccounts({ legacyDb: legacy, targetDb: sqlite, now: clock.now() });
  assert.equal(report.accounts.migrated, 1);
  const accountId = deriveLegacyUuidV7(`account:${disabled}`, OLD_CREATED);
  const before = { ...sqlite.prepare('SELECT * FROM accounts WHERE id = ?').get(accountId) };
  assert.equal(before.status, 'suspended');
  assert.match(before.password_hash, LEGACY_PASSWORD_HASH_RE);

  const app = makeApp(d1, clock);
  const response = await loginRequest(app, { username: 'disabled_legacy', password: P1 });
  assert.equal(response.status, 403);
  assert.equal((await readJson(response)).error.code, 'forbidden');
  const after = { ...sqlite.prepare('SELECT * FROM accounts WHERE id = ?').get(accountId) };
  assert.deepEqual(after, before);
  assert.equal(countRows(sqlite, 'sessions'), 0);
});

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

function applyMigrationsToFile(dbPath) {
  const db = new DatabaseSync(dbPath);
  db.exec('PRAGMA foreign_keys = ON');
  const files = readdirSync(MIGRATIONS_DIR)
    .filter((name) => /^\d+_.+\.sql$/.test(name))
    .sort((a, b) => Number(a.split('_', 1)[0]) - Number(b.split('_', 1)[0]));
  for (const name of files) {
    const sql = readFileSync(path.join(MIGRATIONS_DIR, name), 'utf8');
    db.exec('BEGIN IMMEDIATE');
    try {
      db.exec(sql);
      db.exec('COMMIT');
    } catch (error) {
      try {
        db.exec('ROLLBACK');
      } catch {
        // ignore
      }
      throw error;
    }
  }
  db.close();
}

test('CLI migrates file databases, supports --dry-run/--report and exits non-zero on errors', () => {
  const dir = mkdtempSync(path.join(tmpdir(), 'zfvoice-legacy-migrate-'));
  const toolPath = fileURLToPath(new URL('../../tools/legacy-account-migration.mjs', import.meta.url));
  try {
    const legacyPath = path.join(dir, 'legacy.sqlite');
    const targetPath = path.join(dir, 'target.sqlite');
    const emptyTargetPath = path.join(dir, 'empty.sqlite');
    const reportPath = path.join(dir, 'report.json');

    const legacy = makeLegacyDb({
      file: legacyPath,
      users: [{ id: legacyId('cli-alice'), username: 'alice_01', created_at: OLD_CREATED }],
    });
    legacy.close();
    applyMigrationsToFile(targetPath);
    new DatabaseSync(emptyTargetPath).close();

    // Missing target migrations: non-zero exit, no report/stdout, redacted stderr.
    const failed = spawnSync(
      process.execPath,
      [toolPath, '--legacy', legacyPath, '--target', emptyTargetPath],
      { encoding: 'utf8' },
    );
    assert.notEqual(failed.status, 0);
    assert.equal(failed.stdout, '');
    assert.match(failed.stderr, /migrations|schema_migrations/i);
    assert.ok(!failed.stderr.includes(DUMMY_SALT));
    assert.ok(!failed.stderr.includes(DUMMY_HASH));

    // Dry run: prints the JSON report, writes it atomically, leaves the target untouched.
    const dry = spawnSync(
      process.execPath,
      [toolPath, '--legacy', legacyPath, '--target', targetPath, '--dry-run', '--report', reportPath],
      { encoding: 'utf8' },
    );
    assert.equal(dry.status, 0, dry.stderr);
    const dryReport = JSON.parse(dry.stdout);
    assert.equal(dryReport.dryRun, true);
    assert.equal(dryReport.accounts.migrated, 1);
    assert.deepEqual(JSON.parse(readFileSync(reportPath, 'utf8')), dryReport);
    let check = new DatabaseSync(targetPath);
    assert.equal(countRows(check, 'accounts'), 0);
    check.close();

    // Real run commits and prints the report.
    const real = spawnSync(
      process.execPath,
      [toolPath, '--legacy', legacyPath, '--target', targetPath],
      { encoding: 'utf8' },
    );
    assert.equal(real.status, 0, real.stderr);
    const realReport = JSON.parse(real.stdout);
    assert.equal(realReport.dryRun, false);
    assert.equal(realReport.accounts.migrated, 1);
    check = new DatabaseSync(targetPath);
    const row = { ...check.prepare('SELECT username, id FROM accounts').get() };
    assert.equal(row.username, 'alice_01');
    assert.equal(row.id, deriveLegacyUuidV7(`account:${legacyId('cli-alice')}`, OLD_CREATED));
    check.close();

    // Usage errors exit non-zero without touching databases.
    const usage = spawnSync(process.execPath, [toolPath, '--legacy', legacyPath], { encoding: 'utf8' });
    assert.notEqual(usage.status, 0);
    assert.equal(usage.stdout, '');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
