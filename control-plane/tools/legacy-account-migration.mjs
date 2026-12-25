// One-time compatibility migration: legacy ZFVoice `voice_users` /
// `voice_identities` / `voice_sessions` (old SQLite database) -> control-plane
// `accounts` / `oauth_identities` / `sessions` (migrations 0001..0005).
//
// Zero third-party dependencies: only Node 22 built-ins (`node:sqlite`,
// `node:crypto`, `node:fs`, `node:path`, `node:url`).
//
// Exported API (all pure or DatabaseSync based, usable from tests):
//   migrateLegacyAccounts({ legacyDb, targetDb, now, dryRun }) -> report
//       Runs the whole migration in one explicit transaction on `targetDb`
//       (`BEGIN IMMEDIATE` ... `COMMIT`). `dryRun: true` performs the exact
//       same work inside the transaction and then `ROLLBACK`s, leaving the
//       target database byte-for-byte logically unchanged. Any SQL error
//       rolls the whole transaction back and throws a redacted error.
//   deriveLegacyUuidV7(key, createdAtMs) -> deterministic lowercase UUIDv7
//       SHA-256 over `zfvoice:legacy:<key>` supplies the random bits; the
//       48-bit timestamp comes from the legacy `created_at` milliseconds
//       (invalid / negative -> 0, clamped to 48 bits) so reruns derive the
//       same ID and never duplicate rows.
//   legacyPasswordHashFormat(iterations, saltHex, hashHex) -> string | null
//       Builds `pbkdf2-sha512$<iter>$<saltHex>$<hashHex>` (the legacy hash
//       format verified by routes/accounts.js), or null when any part is
//       outside the verifiable range (1..100000 iterations, 32 lowercase hex
//       salt, 128 lowercase hex hash).
//   convertLegacyPasswordRecord(raw) -> { passwordHash, requiresPasswordReset, reason }
//       Converts the old JSON `password_rec` (`{salt, hash, iter}`) into the
//       legacy hash string, or flags the account for a password reset
//       (`passwordHash: null`) when the record cannot be verified on Workers
//       (e.g. iter 120000 / missing / malformed). Never echoes salt/hash.
//       A record already in the new `pbkdf2-sha256$...` format is preserved.
//   toRfc3339Ms(value) -> RFC3339 UTC with fixed 3-digit milliseconds | null
//   LEGACY_PBKDF2_PREFIX, LEGACY_PBKDF2_MAX_ITERATIONS, ISSUES_LIMIT
//
// Mapping summary (see report counters):
//   - role 'guest' accounts are NOT migrated (`skippedGuests`, reason
//     `guest_account`): the new model has no guest account; visitors use
//     restricted credentials. Roles `user` -> `user`, `admin` -> `operator`
//     (never any server ownership). Status `active` -> `active`,
//     `disabled`/`banned` -> `suspended`. Unknown role/status, invalid
//     username or a username already owned by a different target account are
//     skipped as conflicts (never overwritten or merged).
//   - Old `avatar_ref` (a KV key) and `avatar_color` are not copied; email is
//     not copied; profile columns use the 0004 defaults (bio '', status_message
//     '', profile_version 1). `updated_at` starts at `created_at`.
//   - `oauth_identities`: only providers google/github/steam with a migrated
//     (or already migrated) non-guest owning account. Old email/display_name
//     are never copied. Unknown providers / orphans / guests are skipped;
//     `(provider, provider_subject)` and `(account_id, provider)` uniqueness
//     conflicts are skipped, never merged. `linked_at` = `last_login_at` when
//     valid and >= `created_at`, else `created_at`.
//   - `sessions`: only unexpired sessions (`exp > now`) of migrated non-guest
//     accounts. Expired sessions are skipped (`skippedExpired`). A session
//     whose `token_hash` already exists in the target is counted as
//     `alreadyMigrated` (checked before expiry so reruns stay idempotent).
//     `remember_me = 0` (the old token prefix cannot be recovered from a
//     hash), `last_seen_at = created_at`, never revoked; old ip/ua are not
//     migrated.
//   - `issues` is capped at ISSUES_LIMIT entries; every entry contains only
//     `{ table, legacyId, reason }`. Account issues use the old account id
//     (or a derived UUID for malformed ids); identity/session issues use the
//     derived target UUID so subject strings and token hashes never leak.
//
// CLI:
//   node control-plane/tools/legacy-account-migration.mjs \
//     --legacy <old.sqlite> --target <new.sqlite> [--dry-run] [--report <path>]
// Prints the JSON report to stdout; `--report` writes it atomically. Exit
// code is 0 on success, non-zero on usage/input/migration errors (messages
// are redacted: no hashes, salts, tokens or passwords).

import { createHash, randomBytes } from 'node:crypto';
import { existsSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { DatabaseSync } from 'node:sqlite';

export const LEGACY_PBKDF2_PREFIX = 'pbkdf2-sha512';
export const LEGACY_PBKDF2_MAX_ITERATIONS = 100_000;
export const ISSUES_LIMIT = 100;
export const TARGET_REQUIRED_MIGRATIONS = Object.freeze([1, 2, 3, 4, 5]);

const NEW_PBKDF2_PREFIX = 'pbkdf2-sha256';
const MAX_NEW_PBKDF2_ITERATIONS = 1_000_000;
const NEW_PASSWORD_HASH_RE = /^pbkdf2-sha256\$([0-9]{1,7})\$([A-Za-z0-9_-]{16,64})\$([A-Za-z0-9_-]{32,128})$/;
const LEGACY_PASSWORD_HASH_RE = /^pbkdf2-sha512\$([1-9][0-9]{0,4}|100000)\$([0-9a-f]{32})\$([0-9a-f]{128})$/;
const HEX32_RE = /^[0-9a-f]{32}$/;
const HEX128_RE = /^[0-9a-f]{128}$/;
const TOKEN_HASH_RE = /^[0-9a-f]{64}$/;
const UUID7_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const USERNAME_RE = /^[a-z0-9_]{3,20}$/;
const RFC3339_MS_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;

const SUPPORTED_PROVIDERS = new Set(['google', 'github', 'steam']);
const ACCOUNT_ROLE_MAP = new Map([
  ['user', 'user'],
  ['admin', 'operator'],
]);
const ACCOUNT_STATUS_MAP = new Map([
  ['active', 'active'],
  ['disabled', 'suspended'],
  ['banned', 'suspended'],
]);

const MAX_UUIDV7_TIMESTAMP = (1n << 48n) - 1n;
// JS Date range that still renders as a 4-digit-year RFC3339 UTC string.
const MIN_RFC3339_MS = -62_167_219_200_000;
const MAX_RFC3339_MS = 253_402_300_799_999;

class MigrationError extends Error {
  constructor(message) {
    super(message);
    this.name = 'MigrationError';
    this.code = 'LEGACY_MIGRATION_FAILED';
  }
}

// ---------------------------------------------------------------------------
// Small pure helpers
// ---------------------------------------------------------------------------

/**
 * RFC3339 UTC string with fixed 3-digit milliseconds (e.g.
 * `2026-12-25T08:00:00.000Z`), or null when the value is not a usable epoch
 * millisecond number (non-number, non-finite, or outside years 0000..9999).
 */
export function toRfc3339Ms(value) {
  if (typeof value !== 'number' || !Number.isFinite(value)) return null;
  const ms = Math.trunc(value);
  if (ms < MIN_RFC3339_MS || ms > MAX_RFC3339_MS) return null;
  const iso = new Date(ms).toISOString();
  return RFC3339_MS_RE.test(iso) ? iso : null;
}

function isValidLegacyTimestamp(value) {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 && toRfc3339Ms(value) !== null;
}

/**
 * Deterministic RFC 9562 UUIDv7 derived from a stable legacy record key.
 * Layout: 48-bit created_at ms | version 7 | 12 hash bits | variant 10 |
 * 62 hash bits. Same (key, createdAtMs) always yields the same lowercase ID.
 */
export function deriveLegacyUuidV7(key, createdAtMs) {
  if (typeof key !== 'string' || key.length === 0) {
    throw new TypeError('deriveLegacyUuidV7 requires a non-empty key');
  }
  const digest = createHash('sha256').update(`zfvoice:legacy:${key}`, 'utf8').digest();
  let timestamp = 0n;
  if (typeof createdAtMs === 'number' && Number.isFinite(createdAtMs) && createdAtMs > 0) {
    timestamp = BigInt(Math.trunc(createdAtMs));
    if (timestamp > MAX_UUIDV7_TIMESTAMP) timestamp = MAX_UUIDV7_TIMESTAMP;
  }
  const random = BigInt(`0x${digest.toString('hex')}`);
  const randA = (random >> (256n - 12n)) & 0xfffn;
  const randB = (random >> (256n - 12n - 62n)) & ((1n << 62n) - 1n);
  const value =
    (timestamp << 80n) | (0x7n << 76n) | (randA << 64n) | (0b10n << 62n) | randB;
  const hex = value.toString(16).padStart(32, '0');
  const id = `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
  if (!UUID7_RE.test(id)) {
    throw new Error('derived legacy UUIDv7 failed self-check');
  }
  return id;
}

/**
 * Formats the legacy PBKDF2-HMAC-SHA512 hash string understood by
 * routes/accounts.js: `pbkdf2-sha512$<iter>$<saltHex>$<hashHex>`.
 * Returns null unless every field is verifiable within Workers limits.
 */
export function legacyPasswordHashFormat(iterations, saltHex, hashHex) {
  if (
    !Number.isInteger(iterations) ||
    iterations < 1 ||
    iterations > LEGACY_PBKDF2_MAX_ITERATIONS
  ) {
    return null;
  }
  if (typeof saltHex !== 'string' || !HEX32_RE.test(saltHex)) return null;
  if (typeof hashHex !== 'string' || !HEX128_RE.test(hashHex)) return null;
  const formatted = `${LEGACY_PBKDF2_PREFIX}$${iterations}$${saltHex}$${hashHex}`;
  return LEGACY_PASSWORD_HASH_RE.test(formatted) ? formatted : null;
}

function isAcceptedNewPasswordHash(value) {
  if (typeof value !== 'string' || value.length > 255) return false;
  const match = NEW_PASSWORD_HASH_RE.exec(value);
  if (!match) return false;
  const iterations = Number(match[1]);
  return Number.isSafeInteger(iterations) && iterations >= 1 && iterations <= MAX_NEW_PBKDF2_ITERATIONS;
}

function passwordReset(reason) {
  return { passwordHash: null, requiresPasswordReset: true, reason };
}

function acceptedNewPassword(value) {
  return isAcceptedNewPasswordHash(value)
    ? { passwordHash: value, requiresPasswordReset: false, reason: null }
    : passwordReset('invalid_new_format');
}

/**
 * Converts one legacy `password_rec` value.
 * - Old JSON `{"salt","hash","iter"}` with 1 <= iter <= 100000, 32 lowercase
 *   hex salt and 128 lowercase hex hash -> legacy `pbkdf2-sha512$...` string.
 * - Already-new `pbkdf2-sha256$...` values (raw or JSON string, defensive)
 *   are preserved verbatim.
 * - Everything else (iter 120000, missing iter, bad JSON, malformed
 *   fields) -> `{ passwordHash: null, requiresPasswordReset: true, reason }`.
 * Reasons are stable codes; salt/hash/password never appear in them.
 */
export function convertLegacyPasswordRecord(raw) {
  if (typeof raw !== 'string' || raw === '') return passwordReset('invalid_record');
  if (raw.startsWith(`${NEW_PBKDF2_PREFIX}$`)) return acceptedNewPassword(raw);

  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return passwordReset('invalid_json');
  }
  if (typeof parsed === 'string' && parsed.startsWith(`${NEW_PBKDF2_PREFIX}$`)) {
    return acceptedNewPassword(parsed);
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return passwordReset('invalid_record');
  }
  const iterations = parsed.iter;
  if (typeof iterations !== 'number' || !Number.isInteger(iterations)) {
    return passwordReset('invalid_iterations');
  }
  if (iterations < 1 || iterations > LEGACY_PBKDF2_MAX_ITERATIONS) {
    return passwordReset('iterations_out_of_range');
  }
  const salt = parsed.salt;
  if (typeof salt !== 'string' || !HEX32_RE.test(salt)) return passwordReset('invalid_salt');
  const hash = parsed.hash;
  if (typeof hash !== 'string' || !HEX128_RE.test(hash)) return passwordReset('invalid_hash');
  const passwordHash = legacyPasswordHashFormat(iterations, salt, hash);
  if (passwordHash === null) return passwordReset('invalid_record');
  return { passwordHash, requiresPasswordReset: false, reason: null };
}

function sanitizeDisplayName(value, fallbackUsername) {
  let text = typeof value === 'string' ? value.replace(/[\p{Cc}\u2028\u2029]/gu, '') : '';
  text = text.trim();
  if (text === '') text = fallbackUsername;
  const characters = Array.from(text);
  if (characters.length > 64) {
    text = characters.slice(0, 64).join('').trimEnd();
  }
  if (text === '') text = fallbackUsername;
  return text;
}

// ---------------------------------------------------------------------------
// Report helpers
// ---------------------------------------------------------------------------

function createReport(dryRun, nowMs) {
  return {
    dryRun: dryRun === true,
    generatedAt: toRfc3339Ms(nowMs) ?? new Date().toISOString(),
    legacy: { accounts: 0, identities: 0, sessions: 0 },
    accounts: {
      migrated: 0,
      alreadyMigrated: 0,
      skippedGuests: 0,
      conflicts: 0,
      requiresPasswordReset: 0,
    },
    identities: {
      migrated: 0,
      alreadyMigrated: 0,
      conflicts: 0,
      skippedUnknownProvider: 0,
      skippedMissingAccount: 0,
      skippedGuest: 0,
      skippedInvalid: 0,
    },
    sessions: {
      migrated: 0,
      alreadyMigrated: 0,
      skippedExpired: 0,
      conflicts: 0,
      skippedMissingAccount: 0,
      skippedGuest: 0,
      skippedInvalid: 0,
    },
    issues: [],
    issuesTruncated: 0,
  };
}

function addIssue(report, table, legacyId, reason) {
  if (report.issues.length < ISSUES_LIMIT) {
    report.issues.push({ table, legacyId, reason });
  } else {
    report.issuesTruncated += 1;
  }
}

// ---------------------------------------------------------------------------
// Migration stages
// ---------------------------------------------------------------------------

function normalizeNowMs(now) {
  let ms;
  if (now instanceof Date) ms = now.getTime();
  else if (typeof now === 'number') ms = now;
  else if (typeof now === 'string') ms = Date.parse(now);
  else return null;
  if (!Number.isFinite(ms)) return null;
  return Math.trunc(ms);
}

function tableExists(db, name) {
  const row = db.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?").get(name);
  return Boolean(row);
}

function assertTargetSchema(targetDb) {
  let rows;
  try {
    rows = targetDb.prepare('SELECT version FROM schema_migrations').all();
  } catch {
    throw new Error('target database is not initialized: schema_migrations table is missing');
  }
  const versions = new Set(rows.map((row) => Number(row.version)));
  const missing = TARGET_REQUIRED_MIGRATIONS.filter((version) => !versions.has(version));
  if (missing.length > 0) {
    throw new Error(`target database is missing required migrations: ${missing.join(', ')}`);
  }
  for (const table of ['accounts', 'oauth_identities', 'sessions']) {
    if (!tableExists(targetDb, table)) {
      throw new Error(`target database is missing required table ${table}`);
    }
  }
  const accountColumns = new Set(
    targetDb.prepare('PRAGMA table_info(accounts)').all().map((column) => column.name),
  );
  for (const column of ['profile_version', 'avatar_url', 'bio', 'status_message']) {
    if (!accountColumns.has(column)) {
      throw new Error(`target database accounts table is missing column ${column}`);
    }
  }
}

/**
 * Account issues carry the legacy id when it looks like the old 32-hex id;
 * anything else is replaced by a derived UUID so arbitrary text is never echoed.
 */
function legacyAccountIssueId(legacyId, createdAtMs) {
  if (HEX32_RE.test(legacyId)) return legacyId;
  return deriveLegacyUuidV7(`account-issue:${legacyId}`, createdAtMs);
}

function migrateAccounts(legacyDb, targetDb, report, context) {
  const rows = legacyDb
    .prepare(
      'SELECT id, username, display_name, password_rec, role, status, created_at FROM voice_users ORDER BY id',
    )
    .all();
  report.legacy.accounts = rows.length;

  const findById = targetDb.prepare('SELECT id FROM accounts WHERE id = ?');
  const findByUsername = targetDb.prepare('SELECT id FROM accounts WHERE username = ?');
  const insertAccount = targetDb.prepare(
    `INSERT INTO accounts
       (id, username, email, display_name, avatar_url, avatar_storage_key, password_hash,
        status, platform_role, created_at, updated_at, bio, status_message, profile_version)
     VALUES (?, ?, NULL, ?, NULL, NULL, ?, ?, ?, ?, ?, '', '', 1)`,
  );

  for (const rawRow of rows) {
    const row = { ...rawRow };
    const legacyId = typeof row.id === 'string' ? row.id : String(row.id ?? '');
    const legacyCreatedAt = row.created_at;
    const issueId = legacyAccountIssueId(legacyId, legacyCreatedAt);

    if (row.role === 'guest') {
      report.accounts.skippedGuests += 1;
      if (legacyId !== '') context.guestIds.add(legacyId);
      addIssue(report, 'accounts', issueId, 'guest_account');
      continue;
    }
    if (legacyId === '') {
      report.accounts.conflicts += 1;
      addIssue(report, 'accounts', issueId, 'invalid_id');
      continue;
    }

    const accountId = deriveLegacyUuidV7(`account:${legacyId}`, legacyCreatedAt);
    if (findById.get(accountId)) {
      // Already present (previous run or identical derived id): never overwrite.
      report.accounts.alreadyMigrated += 1;
      context.accountMap.set(legacyId, accountId);
      continue;
    }

    const platformRole = ACCOUNT_ROLE_MAP.get(row.role);
    if (platformRole === undefined) {
      report.accounts.conflicts += 1;
      addIssue(report, 'accounts', issueId, 'unsupported_role');
      continue;
    }
    const username = typeof row.username === 'string' ? row.username.trim().toLowerCase() : '';
    if (!USERNAME_RE.test(username)) {
      report.accounts.conflicts += 1;
      addIssue(report, 'accounts', issueId, 'invalid_username');
      continue;
    }
    const status = ACCOUNT_STATUS_MAP.get(row.status);
    if (status === undefined) {
      report.accounts.conflicts += 1;
      addIssue(report, 'accounts', issueId, 'unsupported_status');
      continue;
    }
    const createdAt = isValidLegacyTimestamp(legacyCreatedAt) ? toRfc3339Ms(legacyCreatedAt) : null;
    if (createdAt === null) {
      report.accounts.conflicts += 1;
      addIssue(report, 'accounts', issueId, 'invalid_created_at');
      continue;
    }
    if (findByUsername.get(username)) {
      // Owned by a different target account (or an earlier legacy row):
      // skip rather than overwrite or merge.
      report.accounts.conflicts += 1;
      addIssue(report, 'accounts', issueId, 'username_taken');
      continue;
    }

    const displayName = sanitizeDisplayName(row.display_name, username);
    const password = convertLegacyPasswordRecord(row.password_rec);
    insertAccount.run(
      accountId,
      username,
      displayName,
      password.passwordHash,
      status,
      platformRole,
      createdAt,
      createdAt,
    );
    report.accounts.migrated += 1;
    if (password.requiresPasswordReset) {
      report.accounts.requiresPasswordReset += 1;
      addIssue(report, 'accounts', issueId, `requires_password_reset:${password.reason}`);
    }
    context.accountMap.set(legacyId, accountId);
  }
}

function resolveTargetAccount(legacyUserId, context) {
  const key = typeof legacyUserId === 'string' ? legacyUserId : String(legacyUserId ?? '');
  if (key !== '' && context.accountMap.has(key)) {
    return { accountId: context.accountMap.get(key), guest: false };
  }
  if (key !== '' && context.guestIds.has(key)) {
    return { accountId: null, guest: true };
  }
  return { accountId: null, guest: false };
}

function migrateIdentities(legacyDb, targetDb, report, context, hasTable) {
  if (!hasTable) return;
  const rows = legacyDb
    .prepare(
      'SELECT provider, subject, user_id, created_at, last_login_at FROM voice_identities ORDER BY provider, subject',
    )
    .all();
  report.legacy.identities = rows.length;

  const findById = targetDb.prepare('SELECT id FROM oauth_identities WHERE id = ?');
  const findBySubject = targetDb.prepare(
    'SELECT id FROM oauth_identities WHERE provider = ? AND provider_subject = ?',
  );
  const findByAccountProvider = targetDb.prepare(
    'SELECT id FROM oauth_identities WHERE account_id = ? AND provider = ?',
  );
  const insertIdentity = targetDb.prepare(
    `INSERT INTO oauth_identities (id, account_id, provider, provider_subject, created_at, linked_at)
     VALUES (?, ?, ?, ?, ?, ?)`,
  );

  for (const rawRow of rows) {
    const row = { ...rawRow };
    const provider = typeof row.provider === 'string' ? row.provider.trim().toLowerCase() : '';
    const subject = typeof row.subject === 'string' ? row.subject.trim() : '';
    // Issue ids are derived UUIDs, never the raw subject/provider string pair.
    const issueId = deriveLegacyUuidV7(`identity:${provider}:${subject}`, row.created_at);

    if (!SUPPORTED_PROVIDERS.has(provider)) {
      report.identities.skippedUnknownProvider += 1;
      addIssue(report, 'oauth_identities', issueId, 'unsupported_provider');
      continue;
    }
    if (subject.length === 0 || subject.length > 255) {
      report.identities.skippedInvalid += 1;
      addIssue(report, 'oauth_identities', issueId, 'invalid_subject');
      continue;
    }
    if (!isValidLegacyTimestamp(row.created_at)) {
      report.identities.skippedInvalid += 1;
      addIssue(report, 'oauth_identities', issueId, 'invalid_created_at');
      continue;
    }
    const createdMs = Math.trunc(row.created_at);
    const createdIso = toRfc3339Ms(createdMs);
    if (createdIso === null) {
      report.identities.skippedInvalid += 1;
      addIssue(report, 'oauth_identities', issueId, 'invalid_created_at');
      continue;
    }

    const resolved = resolveTargetAccount(row.user_id, context);
    if (resolved.guest) {
      report.identities.skippedGuest += 1;
      addIssue(report, 'oauth_identities', issueId, 'guest_account');
      continue;
    }
    if (resolved.accountId === null) {
      report.identities.skippedMissingAccount += 1;
      addIssue(report, 'oauth_identities', issueId, 'missing_account');
      continue;
    }

    let linkedMs = createdMs;
    if (isValidLegacyTimestamp(row.last_login_at)) {
      const candidate = Math.trunc(row.last_login_at);
      if (candidate >= createdMs && toRfc3339Ms(candidate) !== null) linkedMs = candidate;
    }
    const linkedIso = toRfc3339Ms(linkedMs);
    if (linkedIso === null) {
      report.identities.skippedInvalid += 1;
      addIssue(report, 'oauth_identities', issueId, 'invalid_linked_at');
      continue;
    }

    const identityId = deriveLegacyUuidV7(`identity:${provider}:${subject}`, createdMs);
    if (findById.get(identityId)) {
      report.identities.alreadyMigrated += 1;
      continue;
    }
    if (findBySubject.get(provider, subject)) {
      report.identities.conflicts += 1;
      addIssue(report, 'oauth_identities', issueId, 'identity_subject_conflict');
      continue;
    }
    if (findByAccountProvider.get(resolved.accountId, provider)) {
      report.identities.conflicts += 1;
      addIssue(report, 'oauth_identities', issueId, 'account_provider_conflict');
      continue;
    }

    insertIdentity.run(identityId, resolved.accountId, provider, subject, createdIso, linkedIso);
    report.identities.migrated += 1;
  }
}

function migrateSessions(legacyDb, targetDb, report, context, hasTable, nowMs) {
  if (!hasTable) return;
  const rows = legacyDb
    .prepare('SELECT token_hash, user_id, exp, created_at FROM voice_sessions ORDER BY token_hash')
    .all();
  report.legacy.sessions = rows.length;

  const findById = targetDb.prepare('SELECT id FROM sessions WHERE id = ?');
  const findByTokenHash = targetDb.prepare('SELECT id FROM sessions WHERE token_hash = ?');
  const insertSession = targetDb.prepare(
    `INSERT INTO sessions
       (id, account_id, token_hash, remember_me, created_at, expires_at, last_seen_at,
        revoked_at, revoked_reason)
     VALUES (?, ?, ?, 0, ?, ?, ?, NULL, NULL)`,
  );

  for (const rawRow of rows) {
    const row = { ...rawRow };
    const tokenHash = typeof row.token_hash === 'string' ? row.token_hash : '';
    const issueId = deriveLegacyUuidV7(`session:${tokenHash}`, row.created_at);

    if (!TOKEN_HASH_RE.test(tokenHash)) {
      report.sessions.skippedInvalid += 1;
      addIssue(report, 'sessions', issueId, 'invalid_token_hash');
      continue;
    }
    if (findByTokenHash.get(tokenHash)) {
      // Already migrated earlier (checked before expiry so reruns stay idempotent).
      report.sessions.alreadyMigrated += 1;
      continue;
    }
    if (!isValidLegacyTimestamp(row.exp)) {
      report.sessions.skippedInvalid += 1;
      addIssue(report, 'sessions', issueId, 'invalid_expires_at');
      continue;
    }
    const expMs = Math.trunc(row.exp);
    if (expMs <= nowMs) {
      report.sessions.skippedExpired += 1;
      continue;
    }

    const resolved = resolveTargetAccount(row.user_id, context);
    if (resolved.guest) {
      report.sessions.skippedGuest += 1;
      addIssue(report, 'sessions', issueId, 'guest_account');
      continue;
    }
    if (resolved.accountId === null) {
      report.sessions.skippedMissingAccount += 1;
      addIssue(report, 'sessions', issueId, 'missing_account');
      continue;
    }
    if (!isValidLegacyTimestamp(row.created_at)) {
      report.sessions.skippedInvalid += 1;
      addIssue(report, 'sessions', issueId, 'invalid_created_at');
      continue;
    }
    const createdMs = Math.trunc(row.created_at);
    if (expMs <= createdMs) {
      report.sessions.skippedInvalid += 1;
      addIssue(report, 'sessions', issueId, 'expires_before_created');
      continue;
    }
    const createdAt = toRfc3339Ms(createdMs);
    const expiresAt = toRfc3339Ms(expMs);
    if (createdAt === null || expiresAt === null) {
      report.sessions.skippedInvalid += 1;
      addIssue(report, 'sessions', issueId, 'invalid_time_range');
      continue;
    }

    const sessionId = deriveLegacyUuidV7(`session:${tokenHash}`, createdMs);
    if (findById.get(sessionId)) {
      report.sessions.conflicts += 1;
      addIssue(report, 'sessions', issueId, 'session_id_conflict');
      continue;
    }

    insertSession.run(sessionId, resolved.accountId, tokenHash, createdAt, expiresAt, createdAt);
    report.sessions.migrated += 1;
  }
}

// ---------------------------------------------------------------------------
// Public migration entry point
// ---------------------------------------------------------------------------

/**
 * Migrates legacy accounts/identities/sessions into a target database that
 * has migrations 0001..0005 applied. Both arguments must be `DatabaseSync`
 * instances (the target may be wrapped by tests as long as this is the real
 * connection). Synchronous; the whole migration is one transaction.
 */
export function migrateLegacyAccounts({
  legacyDb,
  targetDb,
  now = Date.now(),
  dryRun = false,
} = {}) {
  for (const [name, db] of [
    ['legacyDb', legacyDb],
    ['targetDb', targetDb],
  ]) {
    if (!db || typeof db.prepare !== 'function' || typeof db.exec !== 'function') {
      throw new TypeError(`${name} must be a node:sqlite DatabaseSync connection`);
    }
  }
  if (legacyDb === targetDb) {
    throw new Error('legacy and target databases must be different connections');
  }
  const nowMs = normalizeNowMs(now);
  if (nowMs === null) {
    throw new Error('now must be a valid Date, epoch millisecond number or ISO string');
  }

  // Read-only validation first: refuse un-migrated targets without writing.
  assertTargetSchema(targetDb);
  if (!tableExists(legacyDb, 'voice_users')) {
    throw new Error('legacy database is missing required table voice_users');
  }
  const hasIdentities = tableExists(legacyDb, 'voice_identities');
  const hasSessions = tableExists(legacyDb, 'voice_sessions');

  // Foreign keys must be enabled outside any transaction.
  targetDb.exec('PRAGMA foreign_keys = ON');
  const fk = targetDb.prepare('PRAGMA foreign_keys').get();
  if (!fk || Number(Object.values(fk)[0]) !== 1) {
    throw new Error('failed to enable foreign key enforcement on target database');
  }

  const report = createReport(dryRun === true, nowMs);
  const context = { accountMap: new Map(), guestIds: new Set() };

  targetDb.exec('BEGIN IMMEDIATE');
  try {
    migrateAccounts(legacyDb, targetDb, report, context);
    migrateIdentities(legacyDb, targetDb, report, context, hasIdentities);
    migrateSessions(legacyDb, targetDb, report, context, hasSessions, nowMs);
    if (dryRun === true) targetDb.exec('ROLLBACK');
    else targetDb.exec('COMMIT');
  } catch (error) {
    try {
      targetDb.exec('ROLLBACK');
    } catch {
      // ignore rollback failure; the original failure is reported (redacted)
    }
    if (error instanceof MigrationError) throw error;
    const code = typeof error?.code === 'string' ? error.code : (error?.name ?? 'Error');
    throw new MigrationError(
      `legacy migration failed and was rolled back (${sanitizeErrorText(code)}): ${sanitizeErrorText(error?.message ?? error)}`,
    );
  }

  return report;
}

// ---------------------------------------------------------------------------
// Error redaction
// ---------------------------------------------------------------------------

function sanitizeErrorText(text) {
  return String(text ?? '')
    .split('\n')[0]
    .replace(/pbkdf2-[A-Za-z0-9$_-]+/g, '[redacted]')
    .replace(/[0-9a-fA-F]{32,}/g, '[redacted]')
    .replace(/[A-Za-z0-9_-]{40,}/g, '[redacted]')
    .slice(0, 240);
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

const USAGE =
  'Usage: node control-plane/tools/legacy-account-migration.mjs --legacy <old.sqlite> --target <new.sqlite> [--dry-run] [--report <path>]';

function parseCliArgs(argv) {
  const options = { legacy: null, target: null, dryRun: false, report: null, help: false };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--dry-run') {
      options.dryRun = true;
    } else if (arg === '--help' || arg === '-h') {
      options.help = true;
    } else if (arg === '--legacy' || arg === '--target' || arg === '--report') {
      const value = argv[i + 1];
      if (typeof value !== 'string' || value === '' || value.startsWith('--')) {
        throw new Error(`missing value for ${arg}`);
      }
      options[arg.slice(2)] = value;
      i += 1;
    } else {
      throw new Error('unknown argument (allowed: --legacy, --target, --dry-run, --report, --help)');
    }
  }
  return options;
}

function writeReportAtomically(reportPath, content) {
  const directory = path.dirname(reportPath);
  const tempPath = path.join(
    directory,
    `.${path.basename(reportPath)}.${process.pid}.${randomBytes(6).toString('hex')}.tmp`,
  );
  try {
    writeFileSync(tempPath, content, { encoding: 'utf8', flag: 'wx' });
    renameSync(tempPath, reportPath);
  } catch (error) {
    try {
      unlinkSync(tempPath);
    } catch {
      // temp file may not exist; the original error is more useful
    }
    throw error;
  }
}

function runCli(argv) {
  let options;
  try {
    options = parseCliArgs(argv);
  } catch (error) {
    process.stderr.write(`${sanitizeErrorText(error.message)}\n${USAGE}\n`);
    return 2;
  }
  if (options.help) {
    process.stdout.write(`${USAGE}\n`);
    return 0;
  }
  if (!options.legacy || !options.target) {
    process.stderr.write(`${USAGE}\n`);
    return 2;
  }

  const legacyPath = path.resolve(options.legacy);
  const targetPath = path.resolve(options.target);
  if (legacyPath.toLowerCase() === targetPath.toLowerCase()) {
    process.stderr.write('legacy and target database paths must differ\n');
    return 2;
  }
  if (!existsSync(legacyPath)) {
    process.stderr.write('legacy database file does not exist\n');
    return 1;
  }
  if (!existsSync(targetPath)) {
    process.stderr.write('target database file does not exist\n');
    return 1;
  }
  let reportPath = null;
  if (options.report) {
    reportPath = path.resolve(options.report);
    if (!existsSync(path.dirname(reportPath))) {
      process.stderr.write('report directory does not exist\n');
      return 2;
    }
  }

  let legacyDb;
  let targetDb;
  try {
    legacyDb = new DatabaseSync(legacyPath, { readOnly: true });
    targetDb = new DatabaseSync(targetPath);
    const report = migrateLegacyAccounts({
      legacyDb,
      targetDb,
      now: new Date(),
      dryRun: options.dryRun,
    });
    const json = `${JSON.stringify(report, null, 2)}\n`;
    if (reportPath !== null) writeReportAtomically(reportPath, json);
    process.stdout.write(json);
    return 0;
  } catch (error) {
    process.stderr.write(
      `legacy account migration failed: ${sanitizeErrorText(error?.message ?? error)}\n`,
    );
    return 1;
  } finally {
    try {
      targetDb?.close();
    } catch {
      // ignore close failure
    }
    try {
      legacyDb?.close();
    } catch {
      // ignore close failure
    }
  }
}

function isMainModule() {
  if (!process.argv[1]) return false;
  try {
    const self = fileURLToPath(import.meta.url);
    const entry = path.resolve(process.argv[1]);
    return process.platform === 'win32'
      ? self.toLowerCase() === entry.toLowerCase()
      : self === entry;
  } catch {
    return false;
  }
}

if (isMainModule()) {
  process.exitCode = runCli(process.argv.slice(2));
}
