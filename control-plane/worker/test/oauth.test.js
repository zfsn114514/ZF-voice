// Tests for the OAuth login / linking domain routes (B-04).
// Exercises the real migration schema (including 0005_oauth_states.sql) via the
// in-memory D1 harness. Provider adapters are faked or backed by an injected
// fetch stub, so no test ever touches the network.

import test from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../src/app.js';
import { registerOAuthRoutes } from '../src/routes/oauth.js';
import { registerAccountRoutes } from '../src/routes/accounts.js';
import {
  OAuthProviderError,
  createDefaultOAuthProviders,
  generateCodeVerifier,
  pkceChallengeS256,
} from '../src/auth/oauth.js';
import { isUuid7, sha256Hex, uuidv7 } from '../src/auth/tokens.js';
import { createMemoryD1 } from './helpers/memory-d1.js';
import { makeRequest, readJson, createClock, seedAccount, seedSession } from './helpers/requests.js';

const T0 = '2026-12-25T08:00:00.000Z';
const REDIRECT = 'https://app.zfvoice.test/oauth/callback';
const CODE_VERIFIER_RE = /^[A-Za-z0-9_-]{43,128}$/;
const USERNAME_RE = /^[a-zA-Z0-9_-]{3,32}$/;

const START_KEYS = ['authorizationUrl', 'state', 'expiresAt'];
const CALLBACK_KEYS = ['user', 'session', 'sessionToken', 'requiresLinkConfirmation', 'linkToken'];
const USER_KEYS = ['userId', 'username', 'displayName', 'avatarUrl', 'accountStatus', 'createdAt', 'updatedAt'];
const SESSION_KEYS = ['sessionId', 'userId', 'deviceLabel', 'createdAt', 'lastSeenAt', 'expiresAt', 'revokedAt'];
const IDENTITY_KEYS = ['provider', 'providerSubject', 'userId', 'linkedAt'];
const PAGE_KEYS = ['items', 'nextCursor', 'hasMore'];

function assertKeys(object, expected) {
  assert.deepEqual(Object.keys(object).sort(), [...expected].sort());
}

function assertError(body, code, reason) {
  assert.deepEqual(Object.keys(body), ['error']);
  assert.equal(body.error.code, code);
  assert.equal(typeof body.error.message, 'string');
  assert.ok(body.error.message.length > 0 && body.error.message.length <= 512);
  assert.ok(isUuid7(body.error.requestId));
  if (reason !== undefined) assert.equal(body.error.details?.reason, reason);
}

// ---------------------------------------------------------------------------
// Harness helpers
// ---------------------------------------------------------------------------

function makeFakeProvider(name, options = {}) {
  const cfg = {
    configured: options.configured ?? true,
    profile: {
      subject: options.subject ?? `${name}-sub-1`,
      displayName: options.displayName ?? 'Alice',
      avatarUrl: options.avatarUrl ?? 'https://cdn.example.com/alice.png',
    },
    expectedRedirectUri: options.expectedRedirectUri ?? null,
    error: options.error ?? null,
    authCalls: [],
    exchangeCalls: [],
  };
  const provider = {
    name,
    isConfigured: () => cfg.configured,
    buildAuthorizationUrl(params) {
      cfg.authCalls.push(params);
      const url = new URL(`https://fake-${name}.example.test/authorize`);
      url.searchParams.set('client_state', params.state);
      url.searchParams.set('code_challenge', params.codeChallenge);
      url.searchParams.set('redirect_uri', params.redirectUri);
      if (params.nonce) url.searchParams.set('nonce', params.nonce);
      return url.toString();
    },
    async exchangeCode(params) {
      cfg.exchangeCalls.push(params);
      if (cfg.error) throw cfg.error;
      if (cfg.expectedRedirectUri !== null && params.redirectUri !== cfg.expectedRedirectUri) {
        throw new OAuthProviderError('redirect_uri_mismatch');
      }
      return { ...cfg.profile };
    },
  };
  return { provider, cfg };
}

function makeApp(overrides = {}) {
  const db = overrides.db ?? createMemoryD1();
  const clock = overrides.clock ?? createClock(T0);
  const fakes = {
    google: makeFakeProvider('google', { subject: 'google-sub-1' }),
    github: makeFakeProvider('github', { subject: 'github-sub-1' }),
    steam: makeFakeProvider('steam', { subject: 'steam-sub-1' }),
    ...(overrides.fakes ?? {}),
  };
  const oauthProviders =
    overrides.oauthProviders !== undefined
      ? overrides.oauthProviders
      : {
          google: fakes.google.provider,
          github: fakes.github.provider,
          steam: fakes.steam.provider,
        };
  const app = createApp({
    db,
    now: clock.now,
    fetch: overrides.fetch,
    oauthProviders,
    registerRoutes: (router, deps) => {
      registerOAuthRoutes(router, deps);
      if (overrides.alsoAccounts) registerAccountRoutes(router, deps);
    },
  });
  return { app, db, clock, fakes };
}

function startRequest(app, provider, { redirectUri = REDIRECT, token, key = uuidv7(), body, rawBody, env = {}, headers = {} } = {}) {
  const h = { ...headers };
  if (key !== null) h['Idempotency-Key'] = key;
  if (rawBody !== undefined) {
    return makeRequest(app, 'POST', `/v1/auth/oauth/${provider}/start`, { rawBody, headers: h, token, env });
  }
  return makeRequest(app, 'POST', `/v1/auth/oauth/${provider}/start`, {
    body: body ?? { redirectUri },
    headers: h,
    token,
    env,
  });
}

function callbackRequest(app, provider, { state, code = 'auth-code-1', codeVerifier, key = uuidv7(), body, rawBody, env = {}, headers = {}, token } = {}) {
  const h = { ...headers };
  if (key !== null) h['Idempotency-Key'] = key;
  if (rawBody !== undefined) {
    return makeRequest(app, 'POST', `/v1/auth/oauth/${provider}/callback`, { rawBody, headers: h, env, token });
  }
  const payload = body ?? { code, state, ...(codeVerifier !== undefined ? { codeVerifier } : {}) };
  return makeRequest(app, 'POST', `/v1/auth/oauth/${provider}/callback`, { body: payload, headers: h, env, token });
}

async function startFlow(app, provider, opts = {}) {
  const response = await startRequest(app, provider, opts);
  assert.equal(response.status, 200, `start ${provider} returned ${response.status}`);
  return readJson(response);
}

async function callbackFlow(app, provider, state, opts = {}) {
  const response = await callbackRequest(app, provider, { state, ...opts });
  return { response, body: await readJson(response) };
}

async function fullLogin(app, provider, opts = {}) {
  const started = await startFlow(app, provider, opts);
  return callbackFlow(app, provider, started.state, opts);
}

async function seedIdentity(db, accountId, provider, subject, { linkedAt = T0, createdAt = T0, id = uuidv7() } = {}) {
  await db
    .prepare(
      `INSERT INTO oauth_identities (id, account_id, provider, provider_subject, created_at, linked_at)
       VALUES (?, ?, ?, ?, ?, ?)`,
    )
    .bind(id, accountId, provider, subject, createdAt, linkedAt)
    .run();
  return id;
}

async function count(db, sql, ...params) {
  const row = await db.prepare(sql).bind(...params).first();
  return Number(row.n);
}

function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { 'Content-Type': 'application/json' } });
}

function fakeJwt(payload) {
  const enc = (obj) => Buffer.from(JSON.stringify(obj)).toString('base64url');
  return `${enc({ alg: 'RS256', typ: 'JWT' })}.${enc(payload)}.signature`;
}

// ---------------------------------------------------------------------------
// start endpoint
// ---------------------------------------------------------------------------

test('POST /start returns OAuthStartResult, stores only hashed state and binds PKCE + nonce', async () => {
  const { app, db, fakes } = makeApp();
  const key = uuidv7();
  const response = await startRequest(app, 'google', { key });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('X-Protocol-Version'), '1');
  assert.equal(response.headers.get('Cache-Control'), 'no-store');
  assert.ok(response.headers.get('X-RateLimit-Limit'));
  assert.equal(response.headers.get('Idempotency-Replayed'), null);

  const body = await readJson(response);
  assertKeys(body, START_KEYS);
  assert.match(body.authorizationUrl, /^https:\/\/fake-google\.example\.test\/authorize\?/);
  assert.ok(body.state.length >= 16 && body.state.length <= 256);
  assert.equal(body.expiresAt, '2026-12-25T08:10:00.000Z');

  const url = new URL(body.authorizationUrl);
  assert.equal(url.searchParams.get('client_state'), body.state);
  assert.equal(url.searchParams.get('redirect_uri'), REDIRECT);

  const row = await db.prepare('SELECT * FROM oauth_authorization_states').first();
  assert.equal(row.state_hash, await sha256Hex(body.state));
  assert.notEqual(row.state_hash, body.state);
  assert.ok(!JSON.stringify(row).includes(body.state), 'plaintext state must never be stored');
  assert.equal(row.provider, 'google');
  assert.equal(row.intent, 'login');
  assert.equal(row.link_account_id, null);
  assert.equal(row.redirect_uri, REDIRECT);
  assert.match(row.code_verifier, CODE_VERIFIER_RE);
  assert.ok(row.nonce && row.nonce.length >= 16);
  assert.equal(row.created_at, T0);
  assert.equal(row.expires_at, '2026-12-25T08:10:00.000Z');
  assert.equal(row.consumed_at, null);

  // The authorization URL carries the S256 challenge of the stored verifier, never the verifier itself.
  const challenge = await pkceChallengeS256(row.code_verifier);
  assert.equal(url.searchParams.get('code_challenge'), challenge);
  assert.equal(url.searchParams.get('nonce'), row.nonce);
  assert.ok(!body.authorizationUrl.includes(row.code_verifier));

  // GitHub does not use an OIDC nonce.
  const gh = await startFlow(app, 'github');
  const ghRow = await db.prepare("SELECT * FROM oauth_authorization_states WHERE provider = 'github'").first();
  assert.equal(ghRow.nonce, null);
  assert.equal(new URL(gh.authorizationUrl).searchParams.get('nonce'), null);
  assert.equal(fakes.github.cfg.authCalls.length, 1);
});

test('POST /start validates provider, redirectUri, Idempotency-Key and optional bearer session', async () => {
  const { app, db } = makeApp();

  const badProvider = await startRequest(app, 'gitlab');
  assert.equal(badProvider.status, 400);
  assertError(await readJson(badProvider), 'validation_error');

  const httpUri = await startRequest(app, 'google', { redirectUri: 'http://insecure.example.test/cb' });
  assert.equal(httpUri.status, 400);
  const httpBody = await readJson(httpUri);
  assertError(httpBody, 'validation_error');
  assert.equal(httpBody.error.details.field, 'body.redirectUri');

  const unknownKey = await startRequest(app, 'google', { body: { redirectUri: REDIRECT, extra: true } });
  assert.equal(unknownKey.status, 400);
  assertError(await readJson(unknownKey), 'validation_error');

  const missingKey = await startRequest(app, 'google', { key: null });
  assert.equal(missingKey.status, 400);
  assertError(await readJson(missingKey), 'bad_request');

  const badKey = await startRequest(app, 'google', { key: 'not-a-uuid' });
  assert.equal(badKey.status, 400);
  assertError(await readJson(badKey), 'bad_request');

  const allowlisted = await startRequest(app, 'google', {
    redirectUri: REDIRECT,
    env: { OAUTH_ALLOWED_REDIRECT_URIS: 'https://allowed.example.test/cb' },
  });
  assert.equal(allowlisted.status, 400);
  assertError(await readJson(allowlisted), 'validation_error');

  const invalidToken = await startRequest(app, 'google', { token: 'not-a-real-token-0123456789' });
  assert.equal(invalidToken.status, 401);
  assertError(await readJson(invalidToken), 'unauthorized');

  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_authorization_states'), 0);
});

// ---------------------------------------------------------------------------
// first login / repeated login
// ---------------------------------------------------------------------------

test('first OAuth login creates account, identity and session atomically', async () => {
  const { app, db, fakes } = makeApp();
  const started = await startFlow(app, 'github');
  const { response, body } = await callbackFlow(app, 'github', started.state, { code: 'gh-code-1' });
  assert.equal(response.status, 200);
  assert.equal(response.headers.get('Cache-Control'), 'no-store');

  assertKeys(body, CALLBACK_KEYS);
  assertKeys(body.user, USER_KEYS);
  assertKeys(body.session, SESSION_KEYS);
  assert.equal(body.requiresLinkConfirmation, false);
  assert.equal(body.linkToken, null);
  assert.ok(isUuid7(body.user.userId));
  assert.match(body.user.username, USERNAME_RE);
  assert.ok(body.user.username.startsWith('github_'));
  assert.equal(body.user.displayName, 'Alice');
  assert.equal(body.user.avatarUrl, 'https://cdn.example.com/alice.png');
  assert.equal(body.user.accountStatus, 'active');
  assert.equal(body.user.createdAt, T0);
  assert.equal(body.user.updatedAt, T0);
  assert.ok(isUuid7(body.session.sessionId));
  assert.equal(body.session.userId, body.user.userId);
  assert.equal(body.session.deviceLabel, null);
  assert.equal(body.session.revokedAt, null);
  assert.equal(body.session.expiresAt, '2026-12-26T08:00:00.000Z');
  assert.ok(body.sessionToken.length >= 16 && body.sessionToken.length <= 4096);
  assert.ok(!isUuid7(body.sessionToken));

  // Exchange used the server-stored verifier and redirect_uri only.
  const stateRow = await db.prepare('SELECT * FROM oauth_authorization_states').first();
  assert.equal(stateRow.consumed_at, T0);
  assert.equal(fakes.github.cfg.exchangeCalls.length, 1);
  const exchange = fakes.github.cfg.exchangeCalls[0];
  assert.equal(exchange.code, 'gh-code-1');
  assert.equal(exchange.redirectUri, REDIRECT);
  assert.equal(exchange.codeVerifier, stateRow.code_verifier);
  assert.equal(exchange.nonce, null);

  // Account: no password, active, user role.
  const account = await db.prepare('SELECT * FROM accounts WHERE id = ?').bind(body.user.userId).first();
  assert.equal(account.username, body.user.username);
  assert.equal(account.password_hash, null);
  assert.equal(account.email, null);
  assert.equal(account.status, 'active');
  assert.equal(account.platform_role, 'user');
  assert.equal(account.display_name, 'Alice');
  assert.equal(account.avatar_url, 'https://cdn.example.com/alice.png');

  const identity = await db.prepare('SELECT * FROM oauth_identities').first();
  assert.equal(identity.account_id, body.user.userId);
  assert.equal(identity.provider, 'github');
  assert.equal(identity.provider_subject, 'github-sub-1');
  assert.equal(identity.linked_at, T0);

  // Session token stored only as SHA-256.
  const session = await db.prepare('SELECT * FROM sessions').first();
  assert.equal(session.id, body.session.sessionId);
  assert.equal(session.account_id, body.user.userId);
  assert.equal(session.token_hash, await sha256Hex(body.sessionToken));
  assert.notEqual(session.token_hash, body.sessionToken);
  assert.equal(session.revoked_at, null);

  // Audit trail is redacted.
  const audit = await db.prepare("SELECT * FROM audit_logs WHERE action = 'auth.oauth.login'").first();
  assert.equal(audit.result, 'success');
  assert.equal(audit.target_type, 'oauth_identity');
  assert.equal(audit.target_id, identity.id);
  assert.equal(audit.actor_account_id, body.user.userId);
  assert.deepEqual(JSON.parse(audit.details_json), { provider: 'github', created: true });
  const auditText = JSON.stringify(audit);
  assert.ok(!auditText.includes(body.sessionToken));
  assert.ok(!auditText.includes('gh-code-1'));

  // The issued session authenticates the identities endpoint.
  const identities = await makeRequest(app, 'GET', '/v1/auth/oauth/identities', { token: body.sessionToken });
  assert.equal(identities.status, 200);
  const page = await readJson(identities);
  assertKeys(page, PAGE_KEYS);
  assert.equal(page.items.length, 1);
  assertKeys(page.items[0], IDENTITY_KEYS);
  assert.deepEqual(page.items[0], {
    provider: 'github',
    providerSubject: 'github-sub-1',
    userId: body.user.userId,
    linkedAt: T0,
  });
  assert.equal(page.nextCursor, null);
  assert.equal(page.hasMore, false);
});

test('repeat OAuth login reuses the same account and never creates duplicates', async () => {
  const { app, db } = makeApp();
  const first = await fullLogin(app, 'google');
  assert.equal(first.response.status, 200);

  const second = await fullLogin(app, 'google');
  assert.equal(second.response.status, 200);
  assert.equal(second.body.user.userId, first.body.user.userId);
  assert.notEqual(second.body.session.sessionId, first.body.session.sessionId);
  assert.notEqual(second.body.sessionToken, first.body.sessionToken);
  assert.equal(second.body.requiresLinkConfirmation, false);
  assert.equal(second.body.linkToken, null);

  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions'), 2);
  const audits = await db.prepare("SELECT details_json FROM audit_logs WHERE action = 'auth.oauth.login' ORDER BY rowid ASC").all();
  assert.equal(audits.results.length, 2);
  assert.equal(JSON.parse(audits.results[0].details_json).created, true);
  assert.equal(JSON.parse(audits.results[1].details_json).created, false);
});

// ---------------------------------------------------------------------------
// state / PKCE / redirect validation
// ---------------------------------------------------------------------------

test('callback validates PKCE verifier: mismatch rejected without consuming state, omitted verifier uses stored one', async () => {
  const { app, db, fakes } = makeApp();
  const started = await startFlow(app, 'google');
  const stateRow = await db.prepare('SELECT * FROM oauth_authorization_states').first();

  const wrong = await callbackFlow(app, 'google', started.state, { codeVerifier: 'a'.repeat(43) });
  assert.equal(wrong.response.status, 400);
  assertError(wrong.body, 'bad_request', 'pkce_mismatch');
  assert.equal(fakes.google.cfg.exchangeCalls.length, 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 0);
  const afterWrong = await db.prepare('SELECT consumed_at FROM oauth_authorization_states').first();
  assert.equal(afterWrong.consumed_at, null, 'failed PKCE must not consume the state');

  const malformed = await callbackFlow(app, 'google', started.state, { codeVerifier: 'too-short' });
  assert.equal(malformed.response.status, 400);
  const malformedBody = malformed.body;
  assertError(malformedBody, 'validation_error');
  assert.equal(malformedBody.error.details.field, 'body.codeVerifier');

  // Correct verifier is accepted.
  const ok = await callbackFlow(app, 'google', started.state, { codeVerifier: stateRow.code_verifier });
  assert.equal(ok.response.status, 200);
  assert.equal(ok.body.requiresLinkConfirmation, false);

  // Omitted verifier falls back to the server-stored verifier.
  const second = await fullLogin(app, 'github');
  assert.equal(second.response.status, 200);
  const ghExchange = fakes.github.cfg.exchangeCalls[0];
  const ghState = await db.prepare("SELECT code_verifier FROM oauth_authorization_states WHERE provider = 'github'").first();
  assert.equal(ghExchange.codeVerifier, ghState.code_verifier);
});

test('callback rejects unknown, cross-provider, expired and replayed states', async () => {
  const { app, db, clock } = makeApp();

  // Unknown state.
  const unknown = await callbackFlow(app, 'google', 'z'.repeat(43));
  assert.equal(unknown.response.status, 400);
  assertError(unknown.body, 'bad_request', 'invalid_state');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 0);

  // Cross-provider: state issued for google presented on github callback.
  const googleStart = await startFlow(app, 'google');
  const cross = await callbackFlow(app, 'github', googleStart.state);
  assert.equal(cross.response.status, 409);
  assertError(cross.body, 'conflict', 'provider_mismatch');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 0);
  const googleRow = await db.prepare("SELECT consumed_at FROM oauth_authorization_states WHERE provider = 'google'").first();
  assert.equal(googleRow.consumed_at, null, 'cross-provider attempt must not consume the state');

  // Expired state.
  const expiring = await startFlow(app, 'github');
  clock.advance(601);
  const expired = await callbackFlow(app, 'github', expiring.state);
  assert.equal(expired.response.status, 409);
  assertError(expired.body, 'conflict', 'state_expired');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 0);
  clock.advance(-601);

  // Replay: a successful callback consumes the state; re-presenting it is rejected.
  const replayStart = await startFlow(app, 'github');
  const first = await callbackFlow(app, 'github', replayStart.state);
  assert.equal(first.response.status, 200);
  const sessionsAfterFirst = await count(db, 'SELECT COUNT(*) AS n FROM sessions');

  const replay = await callbackFlow(app, 'github', replayStart.state, { code: 'different-code' });
  assert.equal(replay.response.status, 409);
  assertError(replay.body, 'conflict', 'state_replayed');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions'), sessionsAfterFirst);

  const deniedAudit = await db
    .prepare("SELECT details_json FROM audit_logs WHERE action = 'auth.oauth.callback' AND result = 'denied' ORDER BY occurred_at ASC, id ASC")
    .all();
  const reasons = deniedAudit.results.map((row) => JSON.parse(row.details_json).reason);
  assert.ok(reasons.includes('invalid_state'));
  assert.ok(reasons.includes('provider_mismatch'));
  assert.ok(reasons.includes('state_expired'));
  assert.ok(reasons.includes('state_replayed'));
});

test('callback rejects redirect URI mismatches from the provider and never trusts client redirect URIs', async () => {
  const google = makeFakeProvider('google', { expectedRedirectUri: 'https://other.example.test/cb' });
  const { app, db } = makeApp({ fakes: { google } });
  const started = await startFlow(app, 'google');
  const result = await callbackFlow(app, 'google', started.state);
  assert.equal(result.response.status, 409);
  assertError(result.body, 'conflict', 'redirect_uri_mismatch');
  assert.equal(google.cfg.exchangeCalls.length, 1);
  assert.equal(google.cfg.exchangeCalls[0].redirectUri, REDIRECT);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities'), 0);
});

test('provider failures are mapped to contract errors and never leak raw provider details', async () => {
  const scenarios = [
    { error: new OAuthProviderError('invalid_grant', 'RAW_PROVIDER_DETAIL'), status: 409, code: 'conflict', reason: 'invalid_grant' },
    { error: new OAuthProviderError('timeout', 'RAW_PROVIDER_DETAIL'), status: 408, code: 'request_timeout', reason: undefined },
    { error: new OAuthProviderError('upstream', 'RAW_PROVIDER_DETAIL'), status: 503, code: 'service_unavailable', reason: undefined },
    { error: new OAuthProviderError('invalid_response', 'RAW_PROVIDER_DETAIL'), status: 503, code: 'service_unavailable', reason: undefined },
    { error: new Error('RAW_PROVIDER_DETAIL'), status: 503, code: 'service_unavailable', reason: undefined },
  ];
  for (const scenario of scenarios) {
    const github = makeFakeProvider('github', { error: scenario.error });
    const { app, db } = makeApp({ fakes: { github } });
    const started = await startFlow(app, 'github');
    const { response, body } = await callbackFlow(app, 'github', started.state);
    assert.equal(response.status, scenario.status);
    assertError(body, scenario.code, scenario.reason);
    const raw = JSON.stringify(body);
    assert.ok(!raw.includes('RAW_PROVIDER_DETAIL'), 'raw provider text must never reach clients');
    assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 0);
    assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions'), 0);
    const stateRow = await db.prepare('SELECT consumed_at FROM oauth_authorization_states').first();
    assert.equal(stateRow.consumed_at, T0, 'state stays consumed after a failed exchange');
  }
});

// ---------------------------------------------------------------------------
// identity conflicts / linking
// ---------------------------------------------------------------------------

test('existing provider identity always logs into its owning account and never merges with another account', async () => {
  const { app, db, fakes } = makeApp();
  const ownerId = await seedAccount(db, { username: 'owner_01', passwordHash: 'pw-hash-placeholder', now: T0 });
  await seedIdentity(db, ownerId, 'github', 'shared-sub');
  const otherId = await seedAccount(db, { username: 'other_01', passwordHash: 'pw-hash-placeholder', now: T0 });
  const otherSession = await seedSession(db, otherId, { now: T0 });

  // Anonymous login with the occupied identity logs into the owner, not a new account.
  fakes.github.cfg.profile.subject = 'shared-sub';
  const login = await fullLogin(app, 'github');
  assert.equal(login.response.status, 200);
  assert.equal(login.body.user.userId, ownerId);
  assert.equal(login.body.requiresLinkConfirmation, false);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 2);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities'), 1);

  // A logged-in user trying to link someone else's identity is rejected.
  const linkStart = await startFlow(app, 'github', { token: otherSession.token });
  const conflict = await callbackFlow(app, 'github', linkStart.state);
  assert.equal(conflict.response.status, 409);
  assertError(conflict.body, 'conflict', 'identity_conflict');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 2);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities WHERE account_id = ?', otherId), 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_link_requests'), 0);
  const ownerIdentity = await db.prepare('SELECT account_id FROM oauth_identities').first();
  assert.equal(ownerIdentity.account_id, ownerId);
});

test('authenticated link flow issues a one-time linkToken and confirms via POST /v1/auth/oauth/link', async () => {
  const { app, db, fakes } = makeApp();
  const userId = await seedAccount(db, { username: 'linker_01', passwordHash: 'pw-hash-placeholder', now: T0 });
  const session = await seedSession(db, userId, { now: T0 });

  const started = await startFlow(app, 'github', { token: session.token });
  const stateRow = await db.prepare("SELECT * FROM oauth_authorization_states WHERE provider = 'github'").first();
  assert.equal(stateRow.intent, 'link');
  assert.equal(stateRow.link_account_id, userId);

  fakes.github.cfg.profile = { subject: 'new-gh-sub', displayName: 'Bob GH', avatarUrl: 'https://cdn.example.com/bob.png' };
  const { response, body } = await callbackFlow(app, 'github', started.state);
  assert.equal(response.status, 200);
  assertKeys(body, CALLBACK_KEYS);
  assert.equal(body.requiresLinkConfirmation, true);
  assert.equal(typeof body.linkToken, 'string');
  assert.ok(body.linkToken.length >= 16 && body.linkToken.length <= 4096);
  assert.equal(body.user.userId, userId);
  assert.ok(isUuid7(body.session.sessionId));
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities'), 0, 'identity is not linked before confirmation');

  const pending = await db.prepare('SELECT * FROM oauth_link_requests').first();
  assert.equal(pending.token_hash, await sha256Hex(body.linkToken));
  assert.notEqual(pending.token_hash, body.linkToken);
  assert.ok(!JSON.stringify(pending).includes(body.linkToken), 'plaintext linkToken must never be stored');
  assert.equal(pending.account_id, userId);
  assert.equal(pending.provider, 'github');
  assert.equal(pending.provider_subject, 'new-gh-sub');
  assert.equal(pending.display_name, 'Bob GH');
  assert.equal(pending.avatar_url, 'https://cdn.example.com/bob.png');
  assert.equal(pending.expires_at, '2026-12-25T08:10:00.000Z');
  assert.equal(pending.consumed_at, null);

  // /link requires authentication and an Idempotency-Key.
  const noAuth = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    body: { linkToken: body.linkToken },
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(noAuth.status, 401);
  assertError(await readJson(noAuth), 'unauthorized');
  const noKey = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: body.sessionToken,
    body: { linkToken: body.linkToken },
  });
  assert.equal(noKey.status, 400);
  assertError(await readJson(noKey), 'bad_request');

  // Confirm with the fresh session returned by the callback.
  const linkKey = uuidv7();
  const linkResponse = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: body.sessionToken,
    body: { linkToken: body.linkToken },
    headers: { 'Idempotency-Key': linkKey },
  });
  assert.equal(linkResponse.status, 200);
  assert.equal(linkResponse.headers.get('Idempotency-Replayed'), null);
  const linkedUser = await readJson(linkResponse);
  assertKeys(linkedUser, USER_KEYS);
  assert.equal(linkedUser.userId, userId);

  const identity = await db.prepare('SELECT * FROM oauth_identities').first();
  assert.equal(identity.account_id, userId);
  assert.equal(identity.provider, 'github');
  assert.equal(identity.provider_subject, 'new-gh-sub');
  assert.equal(identity.linked_at, T0);
  const consumed = await db.prepare('SELECT consumed_at FROM oauth_link_requests').first();
  assert.equal(consumed.consumed_at, T0);

  const linkAudit = await db.prepare("SELECT * FROM audit_logs WHERE action = 'auth.oauth.link' AND result = 'success'").first();
  assert.equal(linkAudit.actor_account_id, userId);
  assert.equal(linkAudit.target_type, 'oauth_identity');
  assert.equal(linkAudit.target_id, identity.id);
  assert.deepEqual(JSON.parse(linkAudit.details_json), { provider: 'github' });
  assert.ok(!JSON.stringify(linkAudit).includes(body.linkToken));

  // Idempotent replay returns the stored User.
  const replay = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: body.sessionToken,
    body: { linkToken: body.linkToken },
    headers: { 'Idempotency-Key': linkKey },
  });
  assert.equal(replay.status, 200);
  assert.equal(replay.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replay), linkedUser);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities'), 1);

  // Same key with a different payload is an idempotency conflict.
  const reusedKey = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: body.sessionToken,
    body: { linkToken: 'different-link-token-0123456789' },
    headers: { 'Idempotency-Key': linkKey },
  });
  assert.equal(reusedKey.status, 409);
  assertError(await readJson(reusedKey), 'idempotency_conflict');

  // Reusing the consumed link token with a new key is rejected.
  const reusedToken = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: body.sessionToken,
    body: { linkToken: body.linkToken },
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(reusedToken.status, 409);
  assertError(await readJson(reusedToken), 'conflict', 'link_token_consumed');

  const identities = await makeRequest(app, 'GET', '/v1/auth/oauth/identities', { token: body.sessionToken });
  assert.equal(identities.status, 200);
  const page = await readJson(identities);
  assert.equal(page.items.length, 1);
  assert.equal(page.items[0].providerSubject, 'new-gh-sub');
});

test('link confirmation rejects unknown, foreign, expired and occupied link tokens', async () => {
  const { app, db, clock } = makeApp();
  const userA = await seedAccount(db, { username: 'alice_link', passwordHash: 'pw-hash-placeholder', now: T0 });
  const sessionA = await seedSession(db, userA, { now: T0 });
  const userB = await seedAccount(db, { username: 'bob_link_01', passwordHash: 'pw-hash-placeholder', now: T0 });
  const sessionB = await seedSession(db, userB, { now: T0 });

  // Create a pending link for user A with subject 'a-new-sub'.
  const fakes = {
    google: makeFakeProvider('google', { subject: 'google-sub-1' }),
    github: makeFakeProvider('github', { subject: 'a-new-sub' }),
    steam: makeFakeProvider('steam', { subject: 'steam-sub-1' }),
  };
  const linked = makeApp({ db, clock, fakes });
  const startA = await startFlow(linked.app, 'github', { token: sessionA.token });
  const cbA = await callbackFlow(linked.app, 'github', startA.state);
  assert.equal(cbA.response.status, 200);
  const linkTokenA = cbA.body.linkToken;

  // Unknown token -> 404 not_found.
  const unknown = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: sessionA.token,
    body: { linkToken: 'unknown-link-token-0123456789' },
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(unknown.status, 404);
  assertError(await readJson(unknown), 'not_found');

  // Another account presenting A's token -> 403 forbidden, token not consumed.
  const foreign = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: sessionB.token,
    body: { linkToken: linkTokenA },
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(foreign.status, 403);
  assertError(await readJson(foreign), 'forbidden');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_link_requests WHERE consumed_at IS NOT NULL'), 0);

  // Expired token -> 401 expired.
  clock.advance(601);
  const expired = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: sessionA.token,
    body: { linkToken: linkTokenA },
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(expired.status, 401);
  assertError(await readJson(expired), 'expired');
  clock.advance(-601);

  // Occupied identity: another account takes the subject before confirmation.
  const startA2 = await startFlow(linked.app, 'github', { token: sessionA.token });
  const cbA2 = await callbackFlow(linked.app, 'github', startA2.state);
  assert.equal(cbA2.response.status, 200);
  assert.equal(cbA2.body.requiresLinkConfirmation, true);
  await seedIdentity(db, userB, 'github', 'a-new-sub');
  const occupied = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: sessionA.token,
    body: { linkToken: cbA2.body.linkToken },
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(occupied.status, 409);
  assertError(await readJson(occupied), 'conflict', 'identity_conflict');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities WHERE account_id = ?', userA), 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_link_requests WHERE consumed_at IS NOT NULL'), 0);

  // Account A already linked to a provider cannot link a second identity for it.
  const googleFake = makeFakeProvider('google', { subject: 'a-google-sub' });
  const linkedGoogle = makeApp({ db, clock, fakes: { github: makeFakeProvider('github'), google: googleFake, steam: makeFakeProvider('steam') } });
  await seedIdentity(db, userA, 'google', 'existing-google-sub');
  const startG = await startFlow(linkedGoogle.app, 'google', { token: sessionA.token });
  const cbG = await callbackFlow(linkedGoogle.app, 'google', startG.state);
  assert.equal(cbG.response.status, 409);
  assertError(cbG.body, 'conflict', 'provider_already_linked');
});

test('link intent with an identity already owned by the same account logs in without a new link request', async () => {
  const { app, db } = makeApp();
  const userId = await seedAccount(db, { username: 'already_01', passwordHash: 'pw-hash-placeholder', now: T0 });
  await seedIdentity(db, userId, 'github', 'github-sub-1');
  const session = await seedSession(db, userId, { now: T0 });

  const started = await startFlow(app, 'github', { token: session.token });
  const { response, body } = await callbackFlow(app, 'github', started.state);
  assert.equal(response.status, 200);
  assert.equal(body.user.userId, userId);
  assert.equal(body.requiresLinkConfirmation, false);
  assert.equal(body.linkToken, null);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_link_requests'), 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities'), 1);
  const audit = await db.prepare("SELECT details_json FROM audit_logs WHERE action = 'auth.oauth.login'").first();
  assert.deepEqual(JSON.parse(audit.details_json), { provider: 'github', created: false, linked: true });
});

// ---------------------------------------------------------------------------
// account status
// ---------------------------------------------------------------------------

test('suspended and deleted accounts are rejected with forbidden and receive no session', async () => {
  const { app, db, fakes } = makeApp();

  const suspendedId = await seedAccount(db, { username: 'suspended_1', status: 'suspended', now: T0 });
  await seedIdentity(db, suspendedId, 'github', 'suspended-sub');
  fakes.github.cfg.profile.subject = 'suspended-sub';
  const suspendedLogin = await fullLogin(app, 'github');
  assert.equal(suspendedLogin.response.status, 403);
  assertError(suspendedLogin.body, 'forbidden');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions WHERE account_id = ?', suspendedId), 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 1);

  const deletedId = await seedAccount(db, { username: 'deleted_01', now: T0 });
  await db.prepare("UPDATE accounts SET status = 'deleted', deleted_at = ? WHERE id = ?").bind(T0, deletedId).run();
  await seedIdentity(db, deletedId, 'steam', 'deleted-sub');
  const fakeSteam = makeFakeProvider('steam', { subject: 'deleted-sub' });
  const { app: app2 } = makeApp({ db, fakes: { steam: fakeSteam } });
  const deletedLogin = await fullLogin(app2, 'steam');
  assert.equal(deletedLogin.response.status, 403);
  assertError(deletedLogin.body, 'forbidden');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions WHERE account_id = ?', deletedId), 0);

  // Suspended accounts cannot use authenticated OAuth endpoints either.
  const suspendedSession = await seedSession(db, suspendedId, { now: T0 });
  const list = await makeRequest(app, 'GET', '/v1/auth/oauth/identities', { token: suspendedSession.token });
  assert.equal(list.status, 403);
  assertError(await readJson(list), 'forbidden');
  const link = await makeRequest(app, 'POST', '/v1/auth/oauth/link', {
    token: suspendedSession.token,
    body: { linkToken: 'some-link-token-0123456789' },
    headers: { 'Idempotency-Key': uuidv7() },
  });
  assert.equal(link.status, 403);
  const unlink = await makeRequest(app, 'DELETE', '/v1/auth/oauth/github', { token: suspendedSession.token });
  assert.equal(unlink.status, 403);

  const denied = await db
    .prepare("SELECT details_json FROM audit_logs WHERE action = 'auth.oauth.callback' AND result = 'denied'")
    .all();
  assert.ok(denied.results.some((row) => JSON.parse(row.details_json).reason === 'account_inactive'));
});

// ---------------------------------------------------------------------------
// identities pagination / unlink
// ---------------------------------------------------------------------------

test('GET /v1/auth/oauth/identities paginates with account-bound cursors and full Page shape', async () => {
  const { app, db } = makeApp();
  const userId = await seedAccount(db, { username: 'pager_01', passwordHash: 'pw-hash-placeholder', now: T0 });
  const otherId = await seedAccount(db, { username: 'pager_02', passwordHash: 'pw-hash-placeholder', now: T0 });
  const session = await seedSession(db, userId, { now: T0 });
  const otherSession = await seedSession(db, otherId, { now: T0 });

  await seedIdentity(db, userId, 'google', 'sub-google', { linkedAt: '2026-12-25T08:00:00.000Z' });
  await seedIdentity(db, userId, 'github', 'sub-github', { linkedAt: '2026-12-25T08:01:00.000Z' });
  await seedIdentity(db, userId, 'steam', 'sub-steam', { linkedAt: '2026-12-25T08:02:00.000Z' });

  const missing = await makeRequest(app, 'GET', '/v1/auth/oauth/identities');
  assert.equal(missing.status, 401);
  assertError(await readJson(missing), 'unauthorized');

  const first = await makeRequest(app, 'GET', '/v1/auth/oauth/identities?limit=2', { token: session.token });
  assert.equal(first.status, 200);
  const page1 = await readJson(first);
  assertKeys(page1, PAGE_KEYS);
  assert.equal(page1.items.length, 2);
  assert.equal(page1.hasMore, true);
  assert.equal(typeof page1.nextCursor, 'string');
  for (const item of page1.items) {
    assertKeys(item, IDENTITY_KEYS);
    assert.equal(item.userId, userId);
  }
  assert.equal(page1.items[0].provider, 'steam');
  assert.equal(page1.items[1].provider, 'github');

  const second = await makeRequest(app, 'GET', `/v1/auth/oauth/identities?limit=2&cursor=${encodeURIComponent(page1.nextCursor)}`, {
    token: session.token,
  });
  assert.equal(second.status, 200);
  const page2 = await readJson(second);
  assertKeys(page2, PAGE_KEYS);
  assert.equal(page2.items.length, 1);
  assert.equal(page2.items[0].provider, 'google');
  assert.equal(page2.hasMore, false);
  assert.equal(page2.nextCursor, null);

  // Cursor is bound to the requesting account.
  const foreign = await makeRequest(app, 'GET', `/v1/auth/oauth/identities?cursor=${encodeURIComponent(page1.nextCursor)}`, {
    token: otherSession.token,
  });
  assert.equal(foreign.status, 400);
  assertError(await readJson(foreign), 'bad_request');

  const badLimit = await makeRequest(app, 'GET', '/v1/auth/oauth/identities?limit=101', { token: session.token });
  assert.equal(badLimit.status, 400);
  assertError(await readJson(badLimit), 'validation_error');
  const badCursor = await makeRequest(app, 'GET', '/v1/auth/oauth/identities?cursor=!!!!', { token: session.token });
  assert.equal(badCursor.status, 400);
  assertError(await readJson(badCursor), 'validation_error');
  const malformedCursor = await makeRequest(app, 'GET', '/v1/auth/oauth/identities?cursor=abcdefgh', { token: session.token });
  assert.equal(malformedCursor.status, 400);
  assertError(await readJson(malformedCursor), 'bad_request');
});

test('DELETE /v1/auth/oauth/{provider} unlinks with audit and refuses removing the only sign-in method', async () => {
  const { app, db } = makeApp();

  // Account with a password and two identities: unlink one, then the other.
  const withPassword = await seedAccount(db, { username: 'unlink_pw', passwordHash: 'pw-hash-placeholder', now: T0 });
  const sessionPw = await seedSession(db, withPassword, { now: T0 });
  const idGithub = await seedIdentity(db, withPassword, 'github', 'gh-sub');
  await seedIdentity(db, withPassword, 'google', 'g-sub');

  const noAuth = await makeRequest(app, 'DELETE', '/v1/auth/oauth/github');
  assert.equal(noAuth.status, 401);
  assertError(await readJson(noAuth), 'unauthorized');
  const badProvider = await makeRequest(app, 'DELETE', '/v1/auth/oauth/gitlab', { token: sessionPw.token });
  assert.equal(badProvider.status, 400);
  assertError(await readJson(badProvider), 'validation_error');
  const notLinked = await makeRequest(app, 'DELETE', '/v1/auth/oauth/steam', { token: sessionPw.token });
  assert.equal(notLinked.status, 404);
  assertError(await readJson(notLinked), 'not_found');

  const removed = await makeRequest(app, 'DELETE', '/v1/auth/oauth/github', { token: sessionPw.token });
  assert.equal(removed.status, 204);
  assert.equal(await removed.text(), '');
  assert.equal(removed.headers.get('X-Protocol-Version'), '1');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities WHERE account_id = ?', withPassword), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities WHERE account_id = ? AND provider = ?', withPassword, 'github'), 0);
  const audit = await db.prepare("SELECT * FROM audit_logs WHERE action = 'auth.oauth.unlink' AND result = 'success'").first();
  assert.equal(audit.actor_account_id, withPassword);
  assert.equal(audit.target_type, 'oauth_identity');
  assert.equal(audit.target_id, idGithub);
  assert.deepEqual(JSON.parse(audit.details_json), { provider: 'github' });

  const again = await makeRequest(app, 'DELETE', '/v1/auth/oauth/github', { token: sessionPw.token });
  assert.equal(again.status, 404);

  // Password still allows removing the last identity.
  const lastWithPassword = await makeRequest(app, 'DELETE', '/v1/auth/oauth/google', { token: sessionPw.token });
  assert.equal(lastWithPassword.status, 204);

  // Account without a password: a single identity is the only sign-in method.
  const noPassword = await seedAccount(db, { username: 'unlink_np', passwordHash: null, now: T0 });
  const sessionNp = await seedSession(db, noPassword, { now: T0 });
  await seedIdentity(db, noPassword, 'google', 'only-google');
  const refused = await makeRequest(app, 'DELETE', '/v1/auth/oauth/google', { token: sessionNp.token });
  assert.equal(refused.status, 409);
  assertError(await readJson(refused), 'conflict', 'last_sign_in_method');
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities WHERE account_id = ?', noPassword), 1);
  const deniedAudit = await db.prepare("SELECT * FROM audit_logs WHERE action = 'auth.oauth.unlink' AND result = 'denied'").first();
  assert.equal(deniedAudit.actor_account_id, noPassword);
  assert.deepEqual(JSON.parse(deniedAudit.details_json), { provider: 'google', reason: 'last_sign_in_method' });

  // With two identities and no password, the first unlink succeeds and the second is refused.
  await seedIdentity(db, noPassword, 'github', 'second-github');
  const firstOfTwo = await makeRequest(app, 'DELETE', '/v1/auth/oauth/github', { token: sessionNp.token });
  assert.equal(firstOfTwo.status, 204);
  const secondOfTwo = await makeRequest(app, 'DELETE', '/v1/auth/oauth/google', { token: sessionNp.token });
  assert.equal(secondOfTwo.status, 409);
  assertError(await readJson(secondOfTwo), 'conflict', 'last_sign_in_method');
});

// ---------------------------------------------------------------------------
// configuration + idempotency
// ---------------------------------------------------------------------------

test('missing provider env returns 503 service_unavailable and real adapters build HTTPS URLs without leaking secrets', async () => {
  const { app } = makeApp({ oauthProviders: {} });

  for (const provider of ['google', 'github', 'steam']) {
    const res = await startRequest(app, provider, { env: {} });
    assert.equal(res.status, 503, `${provider} start should be 503 without env`);
    assertError(await readJson(res), 'service_unavailable');
    const cb = await callbackFlow(app, provider, 'a'.repeat(43), { env: {} });
    assert.equal(cb.response.status, 503);
    assertError(cb.body, 'service_unavailable');
  }

  // Partial configuration (missing secret) is still unavailable.
  const partial = await startRequest(app, 'google', { env: { OAUTH_GOOGLE_CLIENT_ID: 'google-client-id' } });
  assert.equal(partial.status, 503);
  assertError(await readJson(partial), 'service_unavailable');

  const env = {
    OAUTH_GOOGLE_CLIENT_ID: 'google-client-id',
    OAUTH_GOOGLE_CLIENT_SECRET: 'google-client-secret-value',
    OAUTH_GITHUB_CLIENT_ID: 'github-client-id',
    OAUTH_GITHUB_CLIENT_SECRET: 'github-client-secret-value',
    OAUTH_STEAM_API_KEY: 'steam-api-key-value',
  };
  const google = await startFlow(app, 'google', { env });
  const googleUrl = new URL(google.authorizationUrl);
  assert.equal(googleUrl.origin + googleUrl.pathname, 'https://accounts.google.com/o/oauth2/v2/auth');
  assert.equal(googleUrl.searchParams.get('client_id'), 'google-client-id');
  assert.equal(googleUrl.searchParams.get('redirect_uri'), REDIRECT);
  assert.equal(googleUrl.searchParams.get('response_type'), 'code');
  assert.equal(googleUrl.searchParams.get('code_challenge_method'), 'S256');
  assert.equal(googleUrl.searchParams.get('state'), google.state);
  assert.ok(googleUrl.searchParams.get('code_challenge'));
  assert.ok(googleUrl.searchParams.get('nonce'));
  assert.ok(googleUrl.searchParams.get('scope').includes('openid'));
  assert.ok(!google.authorizationUrl.includes('google-client-secret-value'));

  const github = await startFlow(app, 'github', { env });
  const githubUrl = new URL(github.authorizationUrl);
  assert.equal(githubUrl.origin + githubUrl.pathname, 'https://github.com/login/oauth/authorize');
  assert.equal(githubUrl.searchParams.get('client_id'), 'github-client-id');
  assert.equal(githubUrl.searchParams.get('redirect_uri'), REDIRECT);
  assert.equal(githubUrl.searchParams.get('code_challenge_method'), 'S256');
  assert.equal(githubUrl.searchParams.get('state'), github.state);
  assert.ok(!github.authorizationUrl.includes('github-client-secret-value'));

  const steam = await startFlow(app, 'steam', { env });
  const steamUrl = new URL(steam.authorizationUrl);
  assert.equal(steamUrl.origin + steamUrl.pathname, 'https://steamcommunity.com/openid/login');
  assert.equal(steamUrl.searchParams.get('openid.mode'), 'checkid_setup');
  assert.equal(steamUrl.searchParams.get('openid.ns'), 'http://specs.openid.net/auth/2.0');
  const returnTo = new URL(steamUrl.searchParams.get('openid.return_to'));
  assert.equal(returnTo.origin + returnTo.pathname, REDIRECT);
  assert.equal(returnTo.searchParams.get('state'), steam.state);
  assert.equal(steamUrl.searchParams.get('openid.realm'), 'https://app.zfvoice.test');
  assert.ok(!steam.authorizationUrl.includes('steam-api-key-value'));
});

test('start and callback idempotency replay stored responses and reject key reuse', async () => {
  const { app, db } = makeApp();

  // start replay
  const startKey = uuidv7();
  const firstStart = await startRequest(app, 'google', { key: startKey });
  assert.equal(firstStart.status, 200);
  const firstStartBody = await readJson(firstStart);
  const replayStart = await startRequest(app, 'google', { key: startKey });
  assert.equal(replayStart.status, 200);
  assert.equal(replayStart.headers.get('Idempotency-Replayed'), 'true');
  assert.deepEqual(await readJson(replayStart), firstStartBody);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_authorization_states'), 1);

  const startConflict = await startRequest(app, 'google', {
    key: startKey,
    redirectUri: 'https://other.zfvoice.test/cb',
  });
  assert.equal(startConflict.status, 409);
  assertError(await readJson(startConflict), 'idempotency_conflict');

  const otherStart = await startFlow(app, 'google');
  assert.notEqual(otherStart.state, firstStartBody.state);

  // callback replay
  const cbKey = uuidv7();
  const firstCb = await callbackRequest(app, 'google', { state: firstStartBody.state, key: cbKey });
  assert.equal(firstCb.status, 200);
  const firstCbBody = await readJson(firstCb);
  const replayCb = await callbackRequest(app, 'google', { state: firstStartBody.state, key: cbKey });
  assert.equal(replayCb.status, 200);
  assert.equal(replayCb.headers.get('Idempotency-Replayed'), 'true');
  const replayCbBody = await readJson(replayCb);
  assert.deepEqual(replayCbBody, firstCbBody);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 1);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions'), 1);

  const cbConflict = await callbackRequest(app, 'google', {
    state: firstStartBody.state,
    code: 'different-code',
    key: cbKey,
  });
  assert.equal(cbConflict.status, 409);
  assertError(await readJson(cbConflict), 'idempotency_conflict');

  // Missing / malformed Idempotency-Key on callback.
  const noKey = await callbackRequest(app, 'google', { state: otherStart.state, key: null });
  assert.equal(noKey.status, 400);
  assertError(await readJson(noKey), 'bad_request');
  const badKey = await callbackRequest(app, 'google', { state: otherStart.state, key: 'not-uuid' });
  assert.equal(badKey.status, 400);
  assertError(await readJson(badKey), 'bad_request');
});

// ---------------------------------------------------------------------------
// real provider adapters with injected fetch (offline)
// ---------------------------------------------------------------------------

test('real Google and GitHub adapters exchange codes with POST + Accept JSON and fetch profiles', async () => {
  const calls = [];
  let googleNonce = null;
  const fetchMock = async (url, init = {}) => {
    const href = String(url);
    calls.push({ url: href, method: init.method, headers: init.headers ?? {}, body: init.body ?? null });
    if (href === 'https://oauth2.googleapis.com/token') {
      return jsonResponse({
        access_token: 'google-access-token-0123456789',
        token_type: 'Bearer',
        id_token: fakeJwt({ nonce: googleNonce, aud: 'google-client-id' }),
      });
    }
    if (href === 'https://openidconnect.googleapis.com/v1/userinfo') {
      return jsonResponse({ sub: 'google-uid-1', name: 'G User', picture: 'https://cdn.example.com/g.png' });
    }
    if (href === 'https://github.com/login/oauth/access_token') {
      return jsonResponse({ access_token: 'gho_access_token_0123456789', token_type: 'bearer', scope: 'read:user' });
    }
    if (href === 'https://api.github.com/user') {
      return jsonResponse({ id: 12345678, login: 'octo', name: 'Octo Cat', avatar_url: 'https://avatars.example.com/u/1' });
    }
    throw new Error(`unexpected fetch: ${href}`);
  };
  const env = {
    OAUTH_GOOGLE_CLIENT_ID: 'google-client-id',
    OAUTH_GOOGLE_CLIENT_SECRET: 'google-client-secret-value',
    OAUTH_GITHUB_CLIENT_ID: 'github-client-id',
    OAUTH_GITHUB_CLIENT_SECRET: 'github-client-secret-value',
  };
  const { app, db } = makeApp({ oauthProviders: {}, fetch: fetchMock });

  // Google
  const gStart = await startFlow(app, 'google', { env });
  googleNonce = new URL(gStart.authorizationUrl).searchParams.get('nonce');
  const gCb = await callbackFlow(app, 'google', gStart.state, { env, code: 'google-code-1' });
  assert.equal(gCb.response.status, 200);
  assert.ok(gCb.body.user.username.startsWith('google_'));
  assert.equal(gCb.body.user.displayName, 'G User');
  assert.equal(gCb.body.user.avatarUrl, 'https://cdn.example.com/g.png');
  const gIdentity = await db.prepare("SELECT * FROM oauth_identities WHERE provider = 'google'").first();
  assert.equal(gIdentity.provider_subject, 'google-uid-1');

  const gTokenCall = calls.find((c) => c.url === 'https://oauth2.googleapis.com/token');
  assert.equal(gTokenCall.method, 'POST');
  assert.equal(gTokenCall.headers.Accept, 'application/json');
  assert.equal(gTokenCall.headers['Content-Type'], 'application/x-www-form-urlencoded');
  const gForm = new URLSearchParams(gTokenCall.body);
  assert.equal(gForm.get('grant_type'), 'authorization_code');
  assert.equal(gForm.get('code'), 'google-code-1');
  assert.equal(gForm.get('redirect_uri'), REDIRECT);
  assert.equal(gForm.get('client_id'), 'google-client-id');
  assert.equal(gForm.get('client_secret'), 'google-client-secret-value');
  const gState = await db.prepare("SELECT code_verifier FROM oauth_authorization_states WHERE provider = 'google'").first();
  assert.equal(gForm.get('code_verifier'), gState.code_verifier);

  const gUserCall = calls.find((c) => c.url === 'https://openidconnect.googleapis.com/v1/userinfo');
  assert.equal(gUserCall.method, 'GET');
  assert.equal(gUserCall.headers.Authorization, 'Bearer google-access-token-0123456789');
  assert.equal(gUserCall.headers.Accept, 'application/json');

  // GitHub
  const ghStart = await startFlow(app, 'github', { env });
  const ghCb = await callbackFlow(app, 'github', ghStart.state, { env, code: 'gh-code-1' });
  assert.equal(ghCb.response.status, 200);
  assert.ok(ghCb.body.user.username.startsWith('github_'));
  assert.equal(ghCb.body.user.displayName, 'Octo Cat');
  assert.equal(ghCb.body.user.avatarUrl, 'https://avatars.example.com/u/1');
  const ghIdentity = await db.prepare("SELECT * FROM oauth_identities WHERE provider = 'github'").first();
  assert.equal(ghIdentity.provider_subject, '12345678');

  const ghTokenCall = calls.find((c) => c.url === 'https://github.com/login/oauth/access_token');
  assert.equal(ghTokenCall.method, 'POST');
  assert.equal(ghTokenCall.headers.Accept, 'application/json');
  const ghForm = new URLSearchParams(ghTokenCall.body);
  assert.equal(ghForm.get('code'), 'gh-code-1');
  assert.equal(ghForm.get('redirect_uri'), REDIRECT);
  assert.equal(ghForm.get('client_secret'), 'github-client-secret-value');
  const ghUserCall = calls.find((c) => c.url === 'https://api.github.com/user');
  assert.equal(ghUserCall.headers.Authorization, 'Bearer gho_access_token_0123456789');
  assert.equal(ghUserCall.headers.Accept, 'application/vnd.github+json');
  assert.ok(ghUserCall.headers['User-Agent']);

  // Access tokens and client secrets never reach responses, audits or D1 rows.
  const auditText = JSON.stringify((await db.prepare('SELECT * FROM audit_logs').all()).results);
  const identityText = JSON.stringify((await db.prepare('SELECT * FROM oauth_identities').all()).results);
  for (const secret of ['google-access-token-0123456789', 'gho_access_token_0123456789', 'google-client-secret-value', 'github-client-secret-value']) {
    assert.ok(!JSON.stringify(gCb.body).includes(secret));
    assert.ok(!JSON.stringify(ghCb.body).includes(secret));
    assert.ok(!auditText.includes(secret));
    assert.ok(!identityText.includes(secret));
  }
});

test('real provider adapters reject bad nonce, redact token endpoint errors and map timeouts', async () => {
  const env = {
    OAUTH_GOOGLE_CLIENT_ID: 'google-client-id',
    OAUTH_GOOGLE_CLIENT_SECRET: 'google-client-secret-value',
  };

  // Nonce mismatch in the ID token claim -> 409 conflict.
  {
    const { app } = makeApp({
      oauthProviders: {},
      fetch: async () =>
        jsonResponse({
          access_token: 'google-access-token-0123456789',
          id_token: fakeJwt({ nonce: 'wrong-nonce-value', aud: 'google-client-id' }),
        }),
    });
    const started = await startFlow(app, 'google', { env });
    const result = await callbackFlow(app, 'google', started.state, { env });
    assert.equal(result.response.status, 409);
    assertError(result.body, 'conflict', 'invalid_grant');
  }

  // Token endpoint 400 with raw provider description -> conflict, nothing leaked.
  {
    const { app } = makeApp({
      oauthProviders: {},
      fetch: async () =>
        jsonResponse(
          { error: 'bad_verification_code', error_description: 'RAW_PROVIDER_SECRET_DETAIL' },
          400,
        ),
    });
    const started = await startFlow(app, 'google', { env });
    const result = await callbackFlow(app, 'google', started.state, { env });
    assert.equal(result.response.status, 409);
    assertError(result.body, 'conflict', 'invalid_grant');
    const raw = JSON.stringify(result.body);
    assert.ok(!raw.includes('RAW_PROVIDER_SECRET_DETAIL'));
    assert.ok(!raw.includes('bad_verification_code'));
    assert.ok(!raw.includes('google-client-secret-value'));
  }

  // Redirect / non-JSON response -> service_unavailable (redacted).
  {
    const { app } = makeApp({
      oauthProviders: {},
      fetch: async () => new Response('<html>upstream</html>', { status: 200 }),
    });
    const started = await startFlow(app, 'google', { env });
    const result = await callbackFlow(app, 'google', started.state, { env });
    assert.equal(result.response.status, 503);
    assertError(result.body, 'service_unavailable');
    assert.ok(!JSON.stringify(result.body).includes('upstream'));
  }

  // Aborted fetch -> request_timeout.
  {
    const { app } = makeApp({
      oauthProviders: {},
      fetch: async () => {
        const error = new Error('aborted');
        error.name = 'AbortError';
        throw error;
      },
    });
    const started = await startFlow(app, 'google', { env });
    const result = await callbackFlow(app, 'google', started.state, { env });
    assert.equal(result.response.status, 408);
    assertError(result.body, 'request_timeout');
  }
});

test('real Steam adapter uses OpenID 2.0 authorize URL and the Web API profile lookup', async () => {
  const calls = [];
  const fetchMock = async (url, init = {}) => {
    calls.push({ url: String(url), method: init.method, headers: init.headers ?? {} });
    return jsonResponse({
      response: {
        players: [
          {
            steamid: '76561198000000001',
            personaname: 'SteamUser',
            avatarfull: 'https://avatars.steamstatic.com/example.jpg',
          },
        ],
      },
    });
  };
  const env = { OAUTH_STEAM_API_KEY: 'steam-api-key-value' };
  const { app, db } = makeApp({ oauthProviders: {}, fetch: fetchMock });

  const started = await startFlow(app, 'steam', { env });
  const steamUrl = new URL(started.authorizationUrl);
  assert.equal(steamUrl.origin + steamUrl.pathname, 'https://steamcommunity.com/openid/login');
  assert.equal(steamUrl.searchParams.get('openid.mode'), 'checkid_setup');
  assert.ok(steamUrl.searchParams.get('openid.return_to').includes(`state=${started.state}`));

  const claimedId = 'https://steamcommunity.com/openid/id/76561198000000001';
  const ok = await callbackFlow(app, 'steam', started.state, { env, code: claimedId });
  assert.equal(ok.response.status, 200);
  assert.ok(ok.body.user.username.startsWith('steam_'));
  assert.equal(ok.body.user.displayName, 'SteamUser');
  assert.equal(ok.body.user.avatarUrl, 'https://avatars.steamstatic.com/example.jpg');
  const identity = await db.prepare("SELECT * FROM oauth_identities WHERE provider = 'steam'").first();
  assert.equal(identity.provider_subject, '76561198000000001');

  assert.equal(calls.length, 1);
  const apiUrl = new URL(calls[0].url);
  assert.equal(apiUrl.origin + apiUrl.pathname, 'https://api.steampowered.com/ISteamUser/GetPlayerSummaries/v2/');
  assert.equal(apiUrl.searchParams.get('key'), 'steam-api-key-value');
  assert.equal(apiUrl.searchParams.get('steamids'), '76561198000000001');
  assert.equal(calls[0].headers.Accept, 'application/json');
  assert.ok(!JSON.stringify(ok.body).includes('steam-api-key-value'));

  // A claimed_id from any other host is rejected without calling the Web API.
  const badStart = await startFlow(app, 'steam', { env });
  const before = calls.length;
  const bad = await callbackFlow(app, 'steam', badStart.state, {
    env,
    code: 'https://evil.example.test/openid/id/76561198000000001',
  });
  assert.equal(bad.response.status, 409);
  assertError(bad.body, 'conflict', 'invalid_grant');
  assert.equal(calls.length, before);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 1);
});

test('createDefaultOAuthProviders exposes the documented adapter interface', () => {
  const providers = createDefaultOAuthProviders({ fetchImpl: async () => jsonResponse({}) });
  assert.deepEqual(Object.keys(providers).sort(), ['github', 'google', 'steam']);
  for (const name of ['google', 'github', 'steam']) {
    const provider = providers[name];
    assert.equal(provider.name, name);
    assert.equal(typeof provider.isConfigured, 'function');
    assert.equal(typeof provider.buildAuthorizationUrl, 'function');
    assert.equal(typeof provider.exchangeCode, 'function');
    assert.equal(provider.isConfigured({}), false);
  }
  assert.equal(generateCodeVerifier().length, 64);
  assert.equal(CODE_VERIFIER_RE.test(generateCodeVerifier()), true);
});

// ---------------------------------------------------------------------------
// session revocation / account deletion integration
// ---------------------------------------------------------------------------

test('OAuth-issued sessions can be revoked by logout and deleted accounts cascade identities', async () => {
  const { app, db, fakes } = makeApp({ alsoAccounts: true });

  const login1 = await fullLogin(app, 'github');
  assert.equal(login1.response.status, 200);
  const oldUserId = login1.body.user.userId;
  const token1 = login1.body.sessionToken;

  const me = await makeRequest(app, 'GET', '/v1/auth/me', { token: token1 });
  assert.equal(me.status, 200);
  assert.equal((await readJson(me)).userId, oldUserId);

  // Logout revokes the OAuth-issued session.
  const logout = await makeRequest(app, 'POST', '/v1/auth/logout', { token: token1 });
  assert.equal(logout.status, 204);
  const afterLogout = await makeRequest(app, 'GET', '/v1/auth/oauth/identities', { token: token1 });
  assert.equal(afterLogout.status, 401);
  assertError(await readJson(afterLogout), 'unauthorized');

  // Log in again, then delete the account: identities and sessions are removed.
  const login2 = await fullLogin(app, 'github');
  assert.equal(login2.response.status, 200);
  assert.equal(login2.body.user.userId, oldUserId);
  const token2 = login2.body.sessionToken;
  const deleted = await makeRequest(app, 'DELETE', '/v1/account', { token: token2 });
  assert.equal(deleted.status, 204);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM oauth_identities WHERE account_id = ?', oldUserId), 0);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM sessions WHERE account_id = ?', oldUserId), 0);
  const oldAccount = await db.prepare('SELECT status FROM accounts WHERE id = ?').bind(oldUserId).first();
  assert.equal(oldAccount.status, 'deleted');

  // Re-login after deletion creates a fresh account instead of resurrecting the old one.
  fakes.github.cfg.profile.displayName = 'Alice Again';
  const login3 = await fullLogin(app, 'github');
  assert.equal(login3.response.status, 200);
  assert.notEqual(login3.body.user.userId, oldUserId);
  assert.match(login3.body.user.username, USERNAME_RE);
  assert.equal(await count(db, 'SELECT COUNT(*) AS n FROM accounts'), 2);
  const identity = await db.prepare("SELECT account_id FROM oauth_identities WHERE provider = 'github' AND provider_subject = 'github-sub-1'").first();
  assert.equal(identity.account_id, login3.body.user.userId);
});

test('authenticated OAuth endpoints reject missing credentials with 401', async () => {
  const { app } = makeApp();
  const endpoints = [
    ['GET', '/v1/auth/oauth/identities'],
    ['POST', '/v1/auth/oauth/link'],
    ['DELETE', '/v1/auth/oauth/google'],
  ];
  for (const [method, path] of endpoints) {
    const response = await makeRequest(app, method, path);
    assert.equal(response.status, 401, `${method} ${path} should require auth`);
    assertError(await readJson(response), 'unauthorized');
  }
});
