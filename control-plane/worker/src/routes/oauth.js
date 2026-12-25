// OAuth account login / linking routes (B-04).
//
// Contract references: docs/API_CONTRACT.md §1.9, §2.2 and
// docs/contracts/paths/oauth.yaml; schemas oauth/user/session/page/requests.
//
// Endpoints:
//   POST   /v1/auth/oauth/{provider}/start       public + Idempotency-Key
//   POST   /v1/auth/oauth/{provider}/callback    public + Idempotency-Key
//   GET    /v1/auth/oauth/identities             authenticated, cursor paginated
//   POST   /v1/auth/oauth/link                   authenticated + Idempotency-Key
//   DELETE /v1/auth/oauth/{provider}             authenticated
//
// Security model:
//   - `start` stores only SHA-256(state); the plaintext state is returned once.
//     The PKCE code_verifier and (Google) OIDC nonce stay server-side.
//   - `callback` validates state existence, provider binding, expiry, PKCE
//     verifier and then consumes the state with a single guarded UPDATE before
//     exchanging the code. Replays (consumed state) are rejected with 409
//     `conflict` (details.reason = "state_replayed"); the frozen oauth.yaml
//     callback error-code set does not include `replay_rejected`.
//     The plaintext state is handed to the provider adapter so OpenID-style
//     providers can bind `openid.return_to` to this exact one-time flow.
//   - `(provider, provider_subject)` is the identity key: an existing identity
//     logs into its owning account only. A new identity never overwrites or
//     silently merges with another account; authenticated link flows issue a
//     one-time `linkToken` (hash stored in oauth_link_requests) that must be
//     confirmed through POST /v1/auth/oauth/link.
//   - Non-active accounts (suspended / deleted) are rejected with `forbidden`
//     before any session is issued.
//   - Provider client ids/secrets/API keys come from `ctx.env`; missing
//     configuration yields 503 `service_unavailable`. Secrets and provider
//     tokens never appear in responses, audits or thrown messages.

import { ApiError } from '../http/errors.js';
import {
  LIMITS,
  assertEnum,
  assertKnownKeys,
  assertString,
  parsePagination,
  readJsonBodyWithRaw,
  requireIdempotencyKey,
} from '../http/validate.js';
import { randomToken, sha256Hex, uuidv7 } from '../auth/tokens.js';
import { createSessionRecord, resolveSession } from '../auth/sessions.js';
import {
  OAUTH_PROVIDERS,
  OAuthProviderError,
  createDefaultOAuthProviders,
  generateCodeVerifier,
  generateNonce,
  generateState,
  hashState,
  normalizeProviderProfile,
  pkceChallengeS256,
  verifyPkceVerifier,
} from '../auth/oauth.js';
import {
  addSecondsIso,
  all,
  decodeCursor,
  encodeCursor,
  first,
  isUniqueConstraintError,
  nowIso,
  run,
} from '../db/d1.js';
import { writeAuditLog } from '../audit.js';
import { runIdempotent } from '../middleware/idempotency.js';

const OAUTH_STATE_TTL_SECONDS = 600;
const OAUTH_LINK_TTL_SECONDS = 600;
const OAUTH_SESSION_TTL_SECONDS = 86_400;
const HTTPS_URL_RE = /^https:\/\/[^\s]+$/;
const CODE_VERIFIER_RE = /^[A-Za-z0-9_-]{43,128}$/;
const IDEMPOTENCY_CONFLICT_MESSAGE =
  'Idempotency-Key was reused with a different request payload or principal';

const ACCOUNT_COLUMNS =
  'id, username, display_name, avatar_url, password_hash, status, platform_role, created_at, updated_at';

// ---------------------------------------------------------------------------
// Row -> JSON mapping (schema allow-lists only)
// ---------------------------------------------------------------------------

function toUser(row) {
  return {
    userId: row.id,
    username: row.username,
    displayName: row.display_name,
    avatarUrl: row.avatar_url ?? null,
    accountStatus: row.status,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  };
}

function toSession(row) {
  return {
    sessionId: row.id,
    userId: row.account_id,
    deviceLabel: null,
    createdAt: row.created_at,
    lastSeenAt: row.last_seen_at ?? row.created_at,
    expiresAt: row.expires_at,
    revokedAt: row.revoked_at ?? null,
  };
}

function toIdentity(row) {
  return {
    provider: row.provider,
    providerSubject: row.provider_subject,
    userId: row.account_id,
    linkedAt: row.linked_at,
  };
}

function loadAccountRow(ctx, accountId) {
  return first(ctx.db, `SELECT ${ACCOUNT_COLUMNS} FROM accounts WHERE id = ?`, accountId);
}

function findIdentity(ctx, provider, subject) {
  return first(
    ctx.db,
    `SELECT id, account_id, provider, provider_subject, created_at, linked_at
       FROM oauth_identities
      WHERE provider = ? AND provider_subject = ?`,
    provider,
    subject,
  );
}

// ---------------------------------------------------------------------------
// Validation helpers
// ---------------------------------------------------------------------------

function parseProvider(ctx) {
  return assertEnum(ctx.params.provider, 'path.provider', OAUTH_PROVIDERS);
}

function isHttpsUrl(value) {
  return typeof value === 'string' && value.length >= 9 && value.length <= 2048 && HTTPS_URL_RE.test(value);
}

function assertRedirectAllowed(env, redirectUri) {
  const raw = env?.OAUTH_ALLOWED_REDIRECT_URIS;
  if (typeof raw !== 'string' || raw.trim() === '') return;
  const allowed = raw
    .split(',')
    .map((item) => item.trim())
    .filter((item) => item !== '');
  if (allowed.length > 0 && !allowed.includes(redirectUri)) {
    throw ApiError.validation('body.redirectUri', 'is not an allowed redirect URI');
  }
}

/** Returns the configured provider adapter or throws 503 `service_unavailable`. */
function requireConfiguredProvider(providers, providerName, env) {
  const provider = providers[providerName];
  if (
    !provider ||
    typeof provider.buildAuthorizationUrl !== 'function' ||
    typeof provider.exchangeCode !== 'function'
  ) {
    throw new ApiError('service_unavailable', 'OAuth provider is not configured');
  }
  let configured = false;
  try {
    configured = typeof provider.isConfigured === 'function' ? provider.isConfigured(env) === true : false;
  } catch {
    configured = false;
  }
  if (!configured) {
    throw new ApiError('service_unavailable', 'OAuth provider is not configured');
  }
  return provider;
}

/** Maps a redacted provider failure to a contract error (never raw provider text). */
function mapProviderError(error) {
  if (error instanceof OAuthProviderError) {
    if (error.kind === 'timeout') {
      return new ApiError('request_timeout', 'OAuth provider request timed out');
    }
    if (error.kind === 'invalid_grant') {
      return new ApiError('conflict', 'OAuth authorization could not be verified', {
        details: { reason: 'invalid_grant' },
      });
    }
    if (error.kind === 'redirect_uri_mismatch') {
      return new ApiError('conflict', 'OAuth redirect URI did not match', {
        details: { reason: 'redirect_uri_mismatch' },
      });
    }
    return new ApiError('service_unavailable', 'OAuth provider is temporarily unavailable');
  }
  // Adapter bugs / unexpected upstream failures are redacted.
  return new ApiError('service_unavailable', 'OAuth provider is temporarily unavailable');
}

// ---------------------------------------------------------------------------
// Idempotency helpers for public OAuth endpoints
// ---------------------------------------------------------------------------

function requestFingerprint(ctx, rawBody) {
  return sha256Hex(`${ctx.method} ${ctx.url.pathname}\n${rawBody ?? ''}`);
}

async function findPublicIdempotency(ctx, scope, key, fingerprint, principal, nowText) {
  const row = await first(
    ctx.db,
    `SELECT principal, request_hash, response_status, response_body_json, expires_at
       FROM oauth_idempotency_keys
      WHERE scope = ? AND key = ?`,
    scope,
    key,
  );
  if (!row) return null;
  if (row.expires_at <= nowText) {
    await run(
      ctx.db,
      'DELETE FROM oauth_idempotency_keys WHERE scope = ? AND key = ? AND expires_at <= ?',
      scope,
      key,
      nowText,
    );
    return null;
  }
  if (row.request_hash !== fingerprint || row.principal !== principal) {
    throw new ApiError('idempotency_conflict', IDEMPOTENCY_CONFLICT_MESSAGE);
  }
  return row;
}

function replayPublic(ctx, row) {
  const body = row.response_body_json ? JSON.parse(row.response_body_json) : null;
  return ctx.json(body, {
    status: row.response_status,
    headers: { 'Idempotency-Replayed': 'true' },
  });
}

function publicIdempotencyStatement(ctx, { scope, key, principal, fingerprint, status, body, now, nowText }) {
  const serialized = body === null || body === undefined ? null : JSON.stringify(body);
  return ctx.db
    .prepare(
      `INSERT OR IGNORE INTO oauth_idempotency_keys
         (scope, key, principal, request_hash, response_status, response_body_json, created_at, expires_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      scope,
      key,
      principal,
      fingerprint,
      status,
      serialized,
      nowText,
      addSecondsIso(now, LIMITS.idempotencyTtlSeconds),
    );
}

async function finalizePublicResponse(ctx, params) {
  const insert = await publicIdempotencyStatement(ctx, params).run();
  if ((insert?.meta?.changes ?? 0) === 0) {
    const winner = await findPublicIdempotency(
      ctx,
      params.scope,
      params.key,
      params.fingerprint,
      params.principal,
      params.nowText,
    );
    if (winner) return replayPublic(ctx, winner);
  }
  return ctx.json(params.body, { status: params.status });
}

/** Rejects an Idempotency-Key already bound to another account for this scope. */
async function assertNoForeignIdempotencyKey(ctx, scope, key, accountId, nowText) {
  const row = await first(
    ctx.db,
    `SELECT account_id FROM idempotency_keys
      WHERE scope = ? AND key = ? AND account_id <> ? AND expires_at > ?
      LIMIT 1`,
    scope,
    key,
    accountId,
    nowText,
  );
  if (row) throw new ApiError('idempotency_conflict', IDEMPOTENCY_CONFLICT_MESSAGE);
}

// ---------------------------------------------------------------------------
// Session / audit helpers
// ---------------------------------------------------------------------------

async function issueOAuthSession(ctx, accountId, now) {
  const nowText = nowIso(now);
  const frozenCtx = { ...ctx, now: () => now };
  const created = await createSessionRecord(frozenCtx, accountId, { ttlSeconds: OAUTH_SESSION_TTL_SECONDS });
  await run(ctx.db, 'UPDATE sessions SET last_seen_at = ? WHERE id = ?', nowText, created.sessionId);
  const sessionRow = {
    id: created.sessionId,
    account_id: accountId,
    created_at: nowText,
    last_seen_at: nowText,
    expires_at: created.expiresAt,
    revoked_at: null,
  };
  return { session: toSession(sessionRow), sessionToken: created.token };
}

async function auditCallbackDenied(ctx, providerName, reason, actorAccountId = null) {
  await writeAuditLog(ctx, {
    actorAccountId,
    actor: actorAccountId ? { accountId: actorAccountId } : { type: 'anonymous' },
    action: 'auth.oauth.callback',
    targetType: 'oauth_identity',
    targetId: providerName,
    result: 'denied',
    details: { provider: providerName, reason },
  });
}

async function auditLinkDenied(ctx, accountId, providerName, targetId, reason) {
  await writeAuditLog(ctx, {
    actorAccountId: accountId,
    actor: { accountId },
    action: 'auth.oauth.link',
    targetType: 'oauth_identity',
    targetId,
    result: 'denied',
    details: { provider: providerName, reason },
  });
}

/** Deterministic username for a first OAuth login; retries add random entropy. */
async function candidateUsername(providerName, subject, attempt) {
  const digest = await sha256Hex(`${providerName}:${subject}`);
  if (attempt === 0) return `${providerName}_${digest.slice(0, 12)}`;
  const suffix = randomToken(16)
    .toLowerCase()
    .replace(/[^a-z0-9]/g, '')
    .slice(0, 8)
    .padEnd(8, '0');
  return `${providerName}_${digest.slice(0, 8)}_${suffix}`;
}

// ---------------------------------------------------------------------------
// Route registration
// ---------------------------------------------------------------------------

/**
 * Registers the OAuth routes.
 *
 * Injectable dependencies (besides db/now/rateLimiter handled by createApp):
 *   - deps.oauthProviders: partial or full map of provider adapters keyed by
 *     "google" | "github" | "steam" (see src/auth/oauth.js for the interface).
 *   - deps.fetch: fetch implementation used by the default HTTPS adapters.
 */
export function registerOAuthRoutes(router, deps = {}) {
  const providers = {
    ...createDefaultOAuthProviders({ fetchImpl: deps?.fetch }),
    ...(deps?.oauthProviders ?? {}),
  };

  // POST /v1/auth/oauth/{provider}/start -------------------------------------
  router.post('/v1/auth/oauth/:provider/start', async (ctx) => {
    ctx.rateLimit('auth.oauth.start', { limit: 20, windowSeconds: 60, key: ctx.clientKey() });
    const key = requireIdempotencyKey(ctx.request);
    const providerName = parseProvider(ctx);
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);

    assertKnownKeys(value, 'body', ['redirectUri']);
    const redirectUri = assertString(value.redirectUri, 'body.redirectUri', {
      min: 1,
      max: 2048,
      pattern: HTTPS_URL_RE,
    });
    assertRedirectAllowed(ctx.env, redirectUri);

    // Optional bearer session: a valid session binds the state to a link intent.
    const session = await resolveSession(ctx, { required: false });
    const provider = requireConfiguredProvider(providers, providerName, ctx.env);

    const now = ctx.now();
    const nowText = nowIso(now);
    const scope = `auth.oauth.start:${providerName}`;
    const principal = session ? session.accountId : 'anonymous';
    const fingerprint = await requestFingerprint(ctx, raw);

    const existing = await findPublicIdempotency(ctx, scope, key, fingerprint, principal, nowText);
    if (existing) return replayPublic(ctx, existing);

    const state = generateState();
    const stateHash = await hashState(state);
    const codeVerifier = generateCodeVerifier();
    const codeChallenge = await pkceChallengeS256(codeVerifier);
    const nonce = providerName === 'google' ? generateNonce() : null;
    const expiresAt = addSecondsIso(now, OAUTH_STATE_TTL_SECONDS);

    let authorizationUrl;
    try {
      authorizationUrl = provider.buildAuthorizationUrl({
        env: ctx.env,
        redirectUri,
        state,
        codeChallenge,
        nonce,
      });
    } catch {
      throw new ApiError('service_unavailable', 'OAuth provider is not configured');
    }
    if (typeof authorizationUrl !== 'string' || !HTTPS_URL_RE.test(authorizationUrl)) {
      throw new ApiError('service_unavailable', 'OAuth provider is not configured');
    }

    const stateId = uuidv7(now.getTime());
    const body = { authorizationUrl, state, expiresAt };
    const results = await ctx.db.batch([
      ctx.db
        .prepare(
          `INSERT INTO oauth_authorization_states
             (id, state_hash, provider, intent, link_account_id, redirect_uri, code_verifier, nonce, created_at, expires_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        )
        .bind(
          stateId,
          stateHash,
          providerName,
          session ? 'link' : 'login',
          session ? session.accountId : null,
          redirectUri,
          codeVerifier,
          nonce,
          nowText,
          expiresAt,
        ),
      publicIdempotencyStatement(ctx, {
        scope,
        key,
        principal,
        fingerprint,
        status: 200,
        body,
        now,
        nowText,
      }),
    ]);
    if ((results?.[1]?.meta?.changes ?? 0) === 0) {
      const winner = await findPublicIdempotency(ctx, scope, key, fingerprint, principal, nowText);
      if (winner) return replayPublic(ctx, winner);
    }
    return ctx.json(body, { status: 200 });
  });

  // POST /v1/auth/oauth/{provider}/callback ----------------------------------
  router.post('/v1/auth/oauth/:provider/callback', async (ctx) => {
    ctx.rateLimit('auth.oauth.callback', { limit: 20, windowSeconds: 60, key: ctx.clientKey() });
    const key = requireIdempotencyKey(ctx.request);
    const providerName = parseProvider(ctx);
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);

    assertKnownKeys(value, 'body', ['code', 'state', 'codeVerifier']);
    const code = assertString(value.code, 'body.code', { min: 1, max: 512 });
    const state = assertString(value.state, 'body.state', { min: 16, max: 256 });
    let suppliedVerifier = null;
    if (value.codeVerifier !== undefined && value.codeVerifier !== null) {
      suppliedVerifier = assertString(value.codeVerifier, 'body.codeVerifier', {
        min: 43,
        max: 128,
        pattern: CODE_VERIFIER_RE,
      });
    }

    const provider = requireConfiguredProvider(providers, providerName, ctx.env);
    const now = ctx.now();
    const nowText = nowIso(now);
    const scope = `auth.oauth.callback:${providerName}`;
    const principal = 'anonymous';
    const fingerprint = await requestFingerprint(ctx, raw);

    const existingIdem = await findPublicIdempotency(ctx, scope, key, fingerprint, principal, nowText);
    if (existingIdem) return replayPublic(ctx, existingIdem);

    const stateHash = await hashState(state);
    const stateRow = await first(
      ctx.db,
      `SELECT id, state_hash, provider, intent, link_account_id, redirect_uri, code_verifier, nonce,
              created_at, expires_at, consumed_at
         FROM oauth_authorization_states
        WHERE state_hash = ?`,
      stateHash,
    );
    if (!stateRow) {
      await auditCallbackDenied(ctx, providerName, 'invalid_state');
      throw new ApiError('bad_request', 'Invalid OAuth state', { details: { reason: 'invalid_state' } });
    }
    if (stateRow.provider !== providerName) {
      await auditCallbackDenied(ctx, providerName, 'provider_mismatch');
      throw new ApiError('conflict', 'OAuth state was issued for a different provider', {
        details: { reason: 'provider_mismatch' },
      });
    }
    if (stateRow.consumed_at !== null) {
      await auditCallbackDenied(ctx, providerName, 'state_replayed');
      throw new ApiError('conflict', 'OAuth state has already been used', {
        details: { reason: 'state_replayed' },
      });
    }
    if (stateRow.expires_at <= nowText) {
      await auditCallbackDenied(ctx, providerName, 'state_expired');
      throw new ApiError('conflict', 'OAuth state has expired', { details: { reason: 'state_expired' } });
    }
    if (!isHttpsUrl(stateRow.redirect_uri)) {
      await auditCallbackDenied(ctx, providerName, 'redirect_uri_mismatch');
      throw new ApiError('conflict', 'OAuth redirect URI did not match', {
        details: { reason: 'redirect_uri_mismatch' },
      });
    }
    // PKCE: the client may echo the verifier; if supplied it must match the
    // server-stored verifier. Token exchange always uses the stored verifier and
    // the state's redirect_uri (never client-supplied values).
    if (suppliedVerifier !== null && !verifyPkceVerifier(suppliedVerifier, stateRow.code_verifier)) {
      await auditCallbackDenied(ctx, providerName, 'pkce_mismatch');
      throw new ApiError('bad_request', 'PKCE verification failed', { details: { reason: 'pkce_mismatch' } });
    }

    // One-time consumption before the external token exchange.
    const consumed = await run(
      ctx.db,
      `UPDATE oauth_authorization_states
          SET consumed_at = ?
        WHERE id = ? AND consumed_at IS NULL AND expires_at > ?`,
      nowText,
      stateRow.id,
      nowText,
    );
    if ((consumed?.meta?.changes ?? 0) !== 1) {
      await auditCallbackDenied(ctx, providerName, 'state_replayed');
      throw new ApiError('conflict', 'OAuth state has already been used', {
        details: { reason: 'state_replayed' },
      });
    }

    let profile;
    try {
      const rawProfile = await provider.exchangeCode({
        env: ctx.env,
        code,
        redirectUri: stateRow.redirect_uri,
        codeVerifier: stateRow.code_verifier,
        nonce: stateRow.nonce,
        state,
      });
      profile = normalizeProviderProfile(rawProfile);
    } catch (error) {
      const mapped = mapProviderError(error);
      await auditCallbackDenied(ctx, providerName, mapped.details?.reason ?? mapped.code);
      throw mapped;
    }

    const identityRow = await findIdentity(ctx, providerName, profile.subject);

    // 1. Existing identity: only ever logs into its owning account.
    if (identityRow) {
      if (stateRow.intent === 'link' && identityRow.account_id !== stateRow.link_account_id) {
        await auditCallbackDenied(ctx, providerName, 'identity_conflict', stateRow.link_account_id);
        throw new ApiError('conflict', 'OAuth identity is already linked to another account', {
          details: { reason: 'identity_conflict' },
        });
      }
      const accountRow = await loadAccountRow(ctx, identityRow.account_id);
      if (!accountRow || accountRow.status !== 'active') {
        await auditCallbackDenied(ctx, providerName, 'account_inactive');
        throw new ApiError('forbidden', accountRow?.status === 'suspended' ? 'Account is suspended' : 'Account is not active');
      }
      const issued = await issueOAuthSession(ctx, accountRow.id, now);
      await writeAuditLog(ctx, {
        actorAccountId: accountRow.id,
        actor: { accountId: accountRow.id },
        action: 'auth.oauth.login',
        targetType: 'oauth_identity',
        targetId: identityRow.id,
        result: 'success',
        details: { provider: providerName, created: false, linked: stateRow.intent === 'link' },
      });
      return finalizePublicResponse(ctx, {
        scope,
        key,
        principal,
        fingerprint,
        status: 200,
        now,
        nowText,
        body: {
          user: toUser(accountRow),
          session: issued.session,
          sessionToken: issued.sessionToken,
          requiresLinkConfirmation: false,
          linkToken: null,
        },
      });
    }

    // 2. Authenticated link intent with a fresh provider identity: issue a
    //    one-time linkToken and require explicit confirmation via /link.
    if (stateRow.intent === 'link') {
      const accountId = stateRow.link_account_id;
      const accountRow = await loadAccountRow(ctx, accountId);
      if (!accountRow || accountRow.status !== 'active') {
        await auditCallbackDenied(ctx, providerName, 'account_inactive', accountId);
        throw new ApiError('forbidden', accountRow?.status === 'suspended' ? 'Account is suspended' : 'Account is not active');
      }
      const sameProvider = await first(
        ctx.db,
        'SELECT id FROM oauth_identities WHERE account_id = ? AND provider = ?',
        accountId,
        providerName,
      );
      if (sameProvider) {
        await auditCallbackDenied(ctx, providerName, 'provider_already_linked', accountId);
        throw new ApiError('conflict', 'This account already has a linked identity for the provider', {
          details: { reason: 'provider_already_linked' },
        });
      }

      const linkToken = randomToken(32);
      const linkTokenHash = await sha256Hex(linkToken);
      const linkId = uuidv7(now.getTime());
      const linkExpiresAt = addSecondsIso(now, OAUTH_LINK_TTL_SECONDS);
      const issued = await issueOAuthSession(ctx, accountId, now);
      await run(
        ctx.db,
        `INSERT INTO oauth_link_requests
           (id, token_hash, account_id, provider, provider_subject, display_name, avatar_url, created_at, expires_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        linkId,
        linkTokenHash,
        accountId,
        providerName,
        profile.subject,
        profile.displayName,
        profile.avatarUrl,
        nowText,
        linkExpiresAt,
      );
      await writeAuditLog(ctx, {
        actorAccountId: accountId,
        actor: { accountId },
        action: 'auth.oauth.link_requested',
        targetType: 'oauth_identity',
        targetId: linkId,
        result: 'success',
        details: { provider: providerName },
      });
      return finalizePublicResponse(ctx, {
        scope,
        key,
        principal,
        fingerprint,
        status: 200,
        now,
        nowText,
        body: {
          user: toUser(accountRow),
          session: issued.session,
          sessionToken: issued.sessionToken,
          requiresLinkConfirmation: true,
          linkToken,
        },
      });
    }

    // 3. Anonymous login with an unknown identity: create a new account,
    //    identity and session atomically. Never merges with an existing account.
    let created = null;
    let racedIdentity = null;
    for (let attempt = 0; attempt < 5 && !created && !racedIdentity; attempt += 1) {
      const username = await candidateUsername(providerName, profile.subject, attempt);
      const accountId = uuidv7(now.getTime());
      const identityId = uuidv7(now.getTime());
      const sessionId = uuidv7(now.getTime());
      const sessionToken = randomToken();
      const tokenHash = await sha256Hex(sessionToken);
      const sessionExpiresAt = addSecondsIso(now, OAUTH_SESSION_TTL_SECONDS);
      const accountRow = {
        id: accountId,
        username,
        display_name: profile.displayName,
        avatar_url: profile.avatarUrl,
        password_hash: null,
        status: 'active',
        platform_role: 'user',
        created_at: nowText,
        updated_at: nowText,
      };
      const sessionRow = {
        id: sessionId,
        account_id: accountId,
        created_at: nowText,
        last_seen_at: nowText,
        expires_at: sessionExpiresAt,
        revoked_at: null,
      };
      try {
        await ctx.db.batch([
          ctx.db
            .prepare(
              `INSERT INTO accounts
                 (id, username, email, display_name, avatar_url, avatar_storage_key, password_hash,
                  status, platform_role, created_at, updated_at, bio, status_message, profile_version)
               VALUES (?, ?, NULL, ?, ?, NULL, NULL, 'active', 'user', ?, ?, '', '', 1)`,
            )
            .bind(accountId, username, profile.displayName, profile.avatarUrl, nowText, nowText),
          ctx.db
            .prepare(
              `INSERT INTO oauth_identities
                 (id, account_id, provider, provider_subject, created_at, linked_at)
               VALUES (?, ?, ?, ?, ?, ?)`,
            )
            .bind(identityId, accountId, providerName, profile.subject, nowText, nowText),
          ctx.db
            .prepare(
              `INSERT INTO sessions
                 (id, account_id, token_hash, remember_me, created_at, expires_at, last_seen_at)
               VALUES (?, ?, ?, 0, ?, ?, ?)`,
            )
            .bind(sessionId, accountId, tokenHash, nowText, sessionExpiresAt, nowText),
        ]);
        created = { accountRow, identityId, sessionRow, sessionToken };
      } catch (error) {
        if (!isUniqueConstraintError(error)) throw error;
        const raced = await findIdentity(ctx, providerName, profile.subject);
        if (raced) {
          racedIdentity = raced;
          break;
        }
        // Otherwise a username collision: retry with a random suffix.
      }
    }

    if (racedIdentity) {
      // A concurrent callback created this identity first: converge on its account.
      const accountRow = await loadAccountRow(ctx, racedIdentity.account_id);
      if (!accountRow || accountRow.status !== 'active') {
        await auditCallbackDenied(ctx, providerName, 'account_inactive');
        throw new ApiError('forbidden', accountRow?.status === 'suspended' ? 'Account is suspended' : 'Account is not active');
      }
      const issued = await issueOAuthSession(ctx, accountRow.id, now);
      await writeAuditLog(ctx, {
        actorAccountId: accountRow.id,
        actor: { accountId: accountRow.id },
        action: 'auth.oauth.login',
        targetType: 'oauth_identity',
        targetId: racedIdentity.id,
        result: 'success',
        details: { provider: providerName, created: false },
      });
      return finalizePublicResponse(ctx, {
        scope,
        key,
        principal,
        fingerprint,
        status: 200,
        now,
        nowText,
        body: {
          user: toUser(accountRow),
          session: issued.session,
          sessionToken: issued.sessionToken,
          requiresLinkConfirmation: false,
          linkToken: null,
        },
      });
    }

    if (!created) {
      await auditCallbackDenied(ctx, providerName, 'account_creation_failed');
      throw new ApiError('conflict', 'Could not create a unique account for this identity', {
        details: { reason: 'account_creation_failed' },
      });
    }

    await writeAuditLog(ctx, {
      actorAccountId: created.accountRow.id,
      actor: { accountId: created.accountRow.id },
      action: 'auth.oauth.login',
      targetType: 'oauth_identity',
      targetId: created.identityId,
      result: 'success',
      details: { provider: providerName, created: true },
    });
    return finalizePublicResponse(ctx, {
      scope,
      key,
      principal,
      fingerprint,
      status: 200,
      now,
      nowText,
      body: {
        user: toUser(created.accountRow),
        session: toSession(created.sessionRow),
        sessionToken: created.sessionToken,
        requiresLinkConfirmation: false,
        linkToken: null,
      },
    });
  });

  // GET /v1/auth/oauth/identities --------------------------------------------
  router.get('/v1/auth/oauth/identities', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.oauth.identities', { limit: 120, windowSeconds: 60, key: session.accountId });
    const { limit, cursor } = parsePagination(ctx.url);
    const scope = `oauth.identities:${session.accountId}`;

    const params = [session.accountId];
    let where = 'account_id = ?';
    if (cursor !== null) {
      const decoded = decodeCursor(scope, cursor);
      if (typeof decoded.l !== 'string' || typeof decoded.i !== 'string') {
        throw new ApiError('bad_request', 'Invalid cursor for this resource');
      }
      where += ' AND (linked_at < ? OR (linked_at = ? AND id < ?))';
      params.push(decoded.l, decoded.l, decoded.i);
    }

    const rows = await all(
      ctx.db,
      `SELECT id, account_id, provider, provider_subject, linked_at
         FROM oauth_identities
        WHERE ${where}
        ORDER BY linked_at DESC, id DESC
        LIMIT ?`,
      ...params,
      limit + 1,
    );
    const hasMore = rows.length > limit;
    const pageRows = hasMore ? rows.slice(0, limit) : rows;
    const lastRow = pageRows[pageRows.length - 1];
    const nextCursor =
      hasMore && lastRow ? encodeCursor(scope, { l: lastRow.linked_at, i: lastRow.id }) : null;

    return ctx.json({ items: pageRows.map(toIdentity), nextCursor, hasMore });
  });

  // POST /v1/auth/oauth/link -------------------------------------------------
  router.post('/v1/auth/oauth/link', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.oauth.link', { limit: 30, windowSeconds: 60, key: session.accountId });
    const key = requireIdempotencyKey(ctx.request);
    const { value, raw } = await readJsonBodyWithRaw(ctx.request);

    assertKnownKeys(value, 'body', ['linkToken']);
    const linkToken = assertString(value.linkToken, 'body.linkToken', { min: 16, max: 4096 });
    await assertNoForeignIdempotencyKey(ctx, 'auth.oauth.link', key, session.accountId, nowIso(ctx.now()));

    return runIdempotent(ctx, {
      scope: 'auth.oauth.link',
      accountId: session.accountId,
      requestBody: raw,
      handler: async (c) => {
        const now = c.now();
        const currentText = nowIso(now);
        const tokenHash = await sha256Hex(linkToken);
        const pending = await first(
          c.db,
          `SELECT id, account_id, provider, provider_subject, display_name, avatar_url, created_at, expires_at, consumed_at
             FROM oauth_link_requests
            WHERE token_hash = ?`,
          tokenHash,
        );
        if (!pending) throw new ApiError('not_found', 'Link request not found');
        if (pending.account_id !== session.accountId) {
          await auditLinkDenied(c, session.accountId, pending.provider, pending.id, 'link_token_owner_mismatch');
          throw ApiError.forbidden('Link token does not belong to the current account');
        }
        if (pending.consumed_at !== null) {
          throw new ApiError('conflict', 'Link token has already been used', {
            details: { reason: 'link_token_consumed' },
          });
        }
        if (pending.expires_at <= currentText) {
          throw new ApiError('expired', 'Link token has expired');
        }

        const account = await loadAccountRow(c, session.accountId);
        if (!account || account.status !== 'active') {
          await auditLinkDenied(c, session.accountId, pending.provider, pending.id, 'account_inactive');
          throw ApiError.forbidden('Account is not active');
        }

        const existing = await first(
          c.db,
          'SELECT id, account_id FROM oauth_identities WHERE provider = ? AND provider_subject = ?',
          pending.provider,
          pending.provider_subject,
        );
        if (existing && existing.account_id !== session.accountId) {
          await auditLinkDenied(c, session.accountId, pending.provider, pending.id, 'identity_conflict');
          throw new ApiError('conflict', 'OAuth identity is already linked to another account', {
            details: { reason: 'identity_conflict' },
          });
        }
        if (!existing) {
          const sameProvider = await first(
            c.db,
            'SELECT id FROM oauth_identities WHERE account_id = ? AND provider = ?',
            session.accountId,
            pending.provider,
          );
          if (sameProvider) {
            await auditLinkDenied(c, session.accountId, pending.provider, pending.id, 'provider_already_linked');
            throw new ApiError('conflict', 'This account already has a linked identity for the provider', {
              details: { reason: 'provider_already_linked' },
            });
          }
        }

        // One-time consumption guarded by consumed_at IS NULL + expiry.
        const consumed = await run(
          c.db,
          `UPDATE oauth_link_requests
              SET consumed_at = ?
            WHERE id = ? AND consumed_at IS NULL AND expires_at > ?`,
          currentText,
          pending.id,
          currentText,
        );
        if ((consumed?.meta?.changes ?? 0) !== 1) {
          throw new ApiError('conflict', 'Link token has already been used', {
            details: { reason: 'link_token_consumed' },
          });
        }

        let identityId = existing?.id ?? null;
        if (!existing) {
          identityId = uuidv7(now.getTime());
          try {
            await run(
              c.db,
              `INSERT INTO oauth_identities (id, account_id, provider, provider_subject, created_at, linked_at)
               VALUES (?, ?, ?, ?, ?, ?)`,
              identityId,
              session.accountId,
              pending.provider,
              pending.provider_subject,
              currentText,
              currentText,
            );
          } catch (error) {
            if (isUniqueConstraintError(error)) {
              await auditLinkDenied(c, session.accountId, pending.provider, pending.id, 'identity_conflict');
              throw new ApiError('conflict', 'OAuth identity is already linked to another account', {
                details: { reason: 'identity_conflict' },
              });
            }
            throw error;
          }
        }

        const updated = await loadAccountRow(c, session.accountId);
        if (!updated) throw new ApiError('unauthorized', 'Account not found');
        await writeAuditLog(c, {
          actorAccountId: session.accountId,
          actor: { accountId: session.accountId },
          action: 'auth.oauth.link',
          targetType: 'oauth_identity',
          targetId: identityId,
          result: 'success',
          details: { provider: pending.provider },
        });
        return { status: 200, body: toUser(updated) };
      },
    });
  });

  // DELETE /v1/auth/oauth/{provider} -----------------------------------------
  router.delete('/v1/auth/oauth/:provider', async (ctx) => {
    const session = await resolveSession(ctx);
    ctx.rateLimit('auth.oauth.unlink', { limit: 30, windowSeconds: 60, key: session.accountId });
    const providerName = parseProvider(ctx);

    const account = await loadAccountRow(ctx, session.accountId);
    if (!account) throw new ApiError('unauthorized', 'Account not found');
    const identity = await first(
      ctx.db,
      `SELECT id, account_id, provider, provider_subject
         FROM oauth_identities
        WHERE account_id = ? AND provider = ?`,
      session.accountId,
      providerName,
    );
    if (!identity) throw ApiError.notFound('OAuth identity is not linked');

    const countRow = await first(
      ctx.db,
      'SELECT COUNT(*) AS n FROM oauth_identities WHERE account_id = ?',
      session.accountId,
    );
    const identityCount = Number(countRow?.n ?? 0);
    const hasPassword = typeof account.password_hash === 'string' && account.password_hash.length > 0;
    if (identityCount <= 1 && !hasPassword) {
      await writeAuditLog(ctx, {
        actorAccountId: session.accountId,
        actor: { accountId: session.accountId },
        action: 'auth.oauth.unlink',
        targetType: 'oauth_identity',
        targetId: identity.id,
        result: 'denied',
        details: { provider: providerName, reason: 'last_sign_in_method' },
      });
      throw new ApiError('conflict', 'Cannot unlink the only sign-in method', {
        details: { reason: 'last_sign_in_method' },
      });
    }

    await ctx.db.batch([
      ctx.db
        .prepare('DELETE FROM oauth_identities WHERE id = ? AND account_id = ?')
        .bind(identity.id, session.accountId),
      ctx.db
        .prepare('DELETE FROM oauth_link_requests WHERE account_id = ? AND provider = ?')
        .bind(session.accountId, providerName),
    ]);
    await writeAuditLog(ctx, {
      actorAccountId: session.accountId,
      actor: { accountId: session.accountId },
      action: 'auth.oauth.unlink',
      targetType: 'oauth_identity',
      targetId: identity.id,
      result: 'success',
      details: { provider: providerName },
    });
    return ctx.empty(204);
  });
}
