// OAuth 2.0 / OIDC provider helpers for B-04.
//
// Security notes:
//   - PKCE uses S256 only: the server generates a 43..128 char code_verifier,
//     stores it with the one-time authorization state and sends only the
//     SHA-256 `code_challenge` to the provider.
//   - `state` is a 256-bit random value; only its SHA-256 hash is persisted.
//   - Client credentials are read from `ctx.env` at call time and never logged,
//     embedded in responses, or included in thrown error messages.
//   - Provider token endpoints are called with POST +
//     `Accept: application/json`; non-2xx responses, redirects and malformed
//     bodies are rejected without echoing raw upstream error text.
//   - Access tokens are only held in memory for the profile lookup and are
//     never stored or returned.
//   - Google `id_token`s are verified locally (RS256 + JWKS, see ./oidc.js)
//     before any claim is trusted; a token that is missing, unsigned, signed
//     with another algorithm/key or carries mismatched nonce/aud/iss claims is
//     rejected without creating an account, identity or session.
//   - Steam logins require a COMPLETE OpenID 2.0 assertion that Steam itself
//     confirms via `check_authentication`; a bare `claimed_id` URL is never
//     accepted (fail closed).
//
// Dependency injection: `createDefaultOAuthProviders({ fetchImpl })` builds the
// real HTTPS adapters. Routes accept `deps.oauthProviders` to override any
// provider in tests; every adapter implements:
//   {
//     name: 'google' | 'github' | 'steam',
//     isConfigured(env) -> boolean,
//     buildAuthorizationUrl({ env, redirectUri, state, codeChallenge, nonce }) -> string,
//     exchangeCode({ env, code, redirectUri, codeVerifier, nonce, state })
//       -> Promise<{ subject, displayName, avatarUrl }>,
//   }

import { base64UrlEncode, randomToken, sha256Hex } from './tokens.js';
import { GOOGLE_JWKS_URL, IdTokenError, createGoogleIdTokenVerifier } from './oidc.js';

export const OAUTH_PROVIDERS = Object.freeze(['google', 'github', 'steam']);

const PROVIDER_TIMEOUT_MS = 10_000;
const MAX_PROVIDER_RESPONSE_CHARS = 65_536;

/** Safe, redacted provider failure. `kind` drives the contract error mapping. */
export class OAuthProviderError extends Error {
  constructor(kind, message = 'OAuth provider request failed') {
    super(message);
    this.name = 'OAuthProviderError';
    this.kind = kind;
  }
}

// ---------------------------------------------------------------------------
// PKCE, state, nonce and constant-time comparison
// ---------------------------------------------------------------------------

/** Generates a PKCE code_verifier (64 base64url chars, within RFC 7636 43..128). */
export function generateCodeVerifier() {
  return randomToken(48);
}

/** S256 code_challenge = BASE64URL(SHA-256(ASCII(code_verifier))). */
export async function pkceChallengeS256(codeVerifier) {
  if (typeof codeVerifier !== 'string' || codeVerifier.length < 43 || codeVerifier.length > 128) {
    throw new TypeError('codeVerifier must be 43..128 characters');
  }
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(codeVerifier));
  return base64UrlEncode(new Uint8Array(digest));
}

/** Opaque OAuth state (43 base64url chars from 256 random bits). */
export function generateState() {
  return randomToken(32);
}

/** OIDC nonce (43 base64url chars from 256 random bits). */
export function generateNonce() {
  return randomToken(32);
}

/** SHA-256 hex of a state value; only this hash is stored in D1. */
export function hashState(state) {
  return sha256Hex(state);
}

/** Constant-time comparison for equal-length secrets (verifiers, hashes). */
export function timingSafeEqualString(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const left = new TextEncoder().encode(a);
  const right = new TextEncoder().encode(b);
  if (left.length !== right.length) return false;
  let diff = 0;
  for (let i = 0; i < left.length; i += 1) diff |= left[i] ^ right[i];
  return diff === 0;
}

/** Verifies a client-supplied code_verifier against the server-stored one. */
export function verifyPkceVerifier(suppliedVerifier, storedVerifier) {
  return timingSafeEqualString(suppliedVerifier, storedVerifier);
}

// ---------------------------------------------------------------------------
// Profile sanitisation (never trust upstream profile text blindly)
// ---------------------------------------------------------------------------

export function sanitizeDisplayName(value, fallback = 'OAuth user') {
  const safeFallback =
    typeof fallback === 'string' && fallback.replace(/[\u0000-\u001f\u007f]+/g, ' ').trim() !== ''
      ? fallback.replace(/[\u0000-\u001f\u007f]+/g, ' ').trim().slice(0, 64)
      : 'OAuth user';
  if (typeof value !== 'string') return safeFallback;
  const cleaned = value
    .replace(/[\u0000-\u001f\u007f]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 64);
  return cleaned === '' ? safeFallback : cleaned;
}

export function sanitizeAvatarUrl(value) {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  if (trimmed.length < 9 || trimmed.length > 512) return null;
  if (!/^https:\/\/[^\s]+$/.test(trimmed)) return null;
  return trimmed;
}

/** Validates and sanitises a provider profile before it is trusted. */
export function normalizeProviderProfile(raw) {
  const subject = raw?.subject;
  if (
    typeof subject !== 'string' ||
    subject.length < 1 ||
    subject.length > 255 ||
    /[\s\u0000-\u001f\u007f]/.test(subject)
  ) {
    throw new OAuthProviderError('invalid_response');
  }
  return {
    subject,
    displayName: sanitizeDisplayName(raw?.displayName, 'OAuth user'),
    avatarUrl: sanitizeAvatarUrl(raw?.avatarUrl),
  };
}

// ---------------------------------------------------------------------------
// Real HTTPS provider adapters (zero dependencies, Web standard fetch only)
// ---------------------------------------------------------------------------

function nonEmptyString(value) {
  return typeof value === 'string' && value.trim() !== '';
}

function assertAccessToken(token) {
  if (typeof token !== 'string' || token.length < 16 || token.length > 4096) {
    throw new OAuthProviderError('invalid_response');
  }
  return token;
}

async function providerFetch(doFetch, url, init) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), PROVIDER_TIMEOUT_MS);
  let response;
  try {
    response = await doFetch(url, { ...init, signal: controller.signal, redirect: 'manual' });
  } catch (error) {
    if (error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
      throw new OAuthProviderError('timeout');
    }
    throw new OAuthProviderError('unavailable');
  } finally {
    clearTimeout(timer);
  }
  if (response.status >= 300 && response.status < 400) {
    throw new OAuthProviderError('invalid_response');
  }
  if (response.status >= 500) {
    throw new OAuthProviderError('upstream');
  }
  return response;
}

async function readJsonObject(response) {
  let text;
  try {
    text = await response.text();
  } catch {
    throw new OAuthProviderError('invalid_response');
  }
  if (typeof text !== 'string' || text.length > MAX_PROVIDER_RESPONSE_CHARS) {
    throw new OAuthProviderError('invalid_response');
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new OAuthProviderError('invalid_response');
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new OAuthProviderError('invalid_response');
  }
  return parsed;
}

function throwForOAuthErrorBody(data, status) {
  const code = typeof data?.error === 'string' ? data.error : null;
  if (code === 'redirect_uri_mismatch' || code === 'invalid_redirect_uri') {
    throw new OAuthProviderError('redirect_uri_mismatch');
  }
  if (
    code === 'invalid_grant' ||
    code === 'bad_verification_code' ||
    code === 'incorrect_client_credentials' ||
    code === 'invalid_client' ||
    code === 'unauthorized_client' ||
    code === 'access_denied' ||
    code === 'expired_token' ||
    code === 'code_expired'
  ) {
    throw new OAuthProviderError('invalid_grant');
  }
  if (status === 400 || status === 401 || status === 403) {
    throw new OAuthProviderError('invalid_grant');
  }
  throw new OAuthProviderError('upstream');
}

async function postForm(doFetch, url, params) {
  const response = await providerFetch(doFetch, url, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/x-www-form-urlencoded',
      Accept: 'application/json',
    },
    body: new URLSearchParams(params).toString(),
  });
  const data = await readJsonObject(response);
  if (!response.ok || (typeof data.error === 'string' && data.error !== '')) {
    // Raw provider error text/description is intentionally discarded.
    throwForOAuthErrorBody(data, response.status);
  }
  return data;
}

async function getJson(doFetch, url, headers = {}) {
  const response = await providerFetch(doFetch, url, {
    method: 'GET',
    headers: { Accept: 'application/json', ...headers },
  });
  if (!response.ok) {
    if (response.status >= 400 && response.status < 500) {
      throw new OAuthProviderError('invalid_grant');
    }
    throw new OAuthProviderError('upstream');
  }
  return readJsonObject(response);
}

/** Appends a query parameter to a URI (used for OpenID `return_to`). */
function appendQueryParam(uri, key, value) {
  const url = new URL(uri);
  url.searchParams.set(key, value);
  return url.toString();
}

const STEAM_OPENID_ENDPOINT = 'https://steamcommunity.com/openid/login';
const OPENID_NS = 'http://specs.openid.net/auth/2.0';
const STEAM_ID_URL_RE = /^https:\/\/steamcommunity\.com\/openid\/id\/(\d{17})$/;
const MAX_STEAM_ASSERTION_CHARS = 8192;
const STEAM_REQUIRED_ASSERTION_FIELDS = Object.freeze([
  'ns',
  'mode',
  'signed',
  'sig',
  'claimed_id',
  'identity',
  'return_to',
  'realm',
  'op_endpoint',
  'assoc_handle',
  'response_nonce',
]);
// Fields whose values drive the security decisions below must be covered by the
// OpenID signature (`openid.signed`).
const STEAM_REQUIRED_SIGNED_FIELDS = Object.freeze([
  'claimed_id',
  'identity',
  'return_to',
  'response_nonce',
  'assoc_handle',
]);

/** Expected OpenID `op_endpoint` (overridable for tests only). */
function expectedSteamOpEndpoint(env) {
  return nonEmptyString(env?.OAUTH_STEAM_OP_ENDPOINT) ? env.OAUTH_STEAM_OP_ENDPOINT : STEAM_OPENID_ENDPOINT;
}

/** Expected OpenID `realm`; defaults to the redirect URI origin. */
function expectedSteamRealm(env, redirectUri) {
  if (nonEmptyString(env?.OAUTH_STEAM_REALM)) return env.OAUTH_STEAM_REALM;
  return new URL(redirectUri).origin;
}

/** Expected OpenID `return_to`; defaults to the redirect URI bound to `state`. */
function expectedSteamReturnTo(env, redirectUri, state) {
  if (nonEmptyString(env?.OAUTH_STEAM_RETURN_TO)) return env.OAUTH_STEAM_RETURN_TO;
  if (!nonEmptyString(state)) throw new OAuthProviderError('invalid_grant');
  return appendQueryParam(redirectUri, 'state', state);
}


/**
 * Builds the production provider adapters. `fetchImpl` defaults to the global
 * fetch; tests inject a fake fetch to stay offline.
 */
export function createDefaultOAuthProviders({ fetchImpl } = {}) {
  const doFetch = typeof fetchImpl === 'function' ? fetchImpl : (...args) => fetch(...args);

  // One cached JWKS verifier per JWKS URL (the URL is overridable for tests).
  const googleVerifiers = new Map();
  function googleIdTokenVerifier(env) {
    const url = nonEmptyString(env?.OAUTH_GOOGLE_JWKS_URL) ? env.OAUTH_GOOGLE_JWKS_URL : GOOGLE_JWKS_URL;
    let verifier = googleVerifiers.get(url);
    if (!verifier) {
      verifier = createGoogleIdTokenVerifier({ fetchImpl: doFetch, jwksUrl: url });
      googleVerifiers.set(url, verifier);
    }
    return verifier;
  }

  const google = {
    name: 'google',
    isConfigured(env) {
      return nonEmptyString(env?.OAUTH_GOOGLE_CLIENT_ID) && nonEmptyString(env?.OAUTH_GOOGLE_CLIENT_SECRET);
    },
    buildAuthorizationUrl({ env, redirectUri, state, codeChallenge, nonce }) {
      const url = new URL('https://accounts.google.com/o/oauth2/v2/auth');
      url.searchParams.set('client_id', env.OAUTH_GOOGLE_CLIENT_ID);
      url.searchParams.set('redirect_uri', redirectUri);
      url.searchParams.set('response_type', 'code');
      url.searchParams.set('scope', 'openid email profile');
      url.searchParams.set('state', state);
      url.searchParams.set('code_challenge', codeChallenge);
      url.searchParams.set('code_challenge_method', 'S256');
      if (nonce) url.searchParams.set('nonce', nonce);
      url.searchParams.set('prompt', 'select_account');
      return url.toString();
    },
    async exchangeCode({ env, code, redirectUri, codeVerifier, nonce }) {
      const data = await postForm(doFetch, 'https://oauth2.googleapis.com/token', {
        code,
        client_id: env.OAUTH_GOOGLE_CLIENT_ID,
        client_secret: env.OAUTH_GOOGLE_CLIENT_SECRET,
        redirect_uri: redirectUri,
        grant_type: 'authorization_code',
        code_verifier: codeVerifier,
      });
      const accessToken = assertAccessToken(data.access_token);
      // The ID token is mandatory: it is the only proof that the token response
      // belongs to the authorization request we started (nonce binding).
      if (typeof data.id_token !== 'string' || data.id_token === '') {
        throw new OAuthProviderError('invalid_response');
      }
      let claims;
      try {
        claims = await googleIdTokenVerifier(env).verifyIdToken({
          idToken: data.id_token,
          clientId: env.OAUTH_GOOGLE_CLIENT_ID,
          nonce,
        });
      } catch (error) {
        if (error instanceof IdTokenError) throw new OAuthProviderError(error.kind);
        throw new OAuthProviderError('invalid_response');
      }
      // Profile data still comes from the userinfo endpoint, but the subject is
      // taken from the verified ID token and must match the userinfo subject.
      const userinfo = await getJson(doFetch, 'https://openidconnect.googleapis.com/v1/userinfo', {
        Authorization: `Bearer ${accessToken}`,
      });
      if (typeof userinfo.sub !== 'string' || userinfo.sub !== claims.sub) {
        throw new OAuthProviderError('invalid_response');
      }
      return normalizeProviderProfile({
        subject: claims.sub,
        displayName: userinfo.name ?? userinfo.given_name ?? claims.name ?? 'Google user',
        avatarUrl: userinfo.picture ?? claims.picture,
      });
    },
  };

  const github = {
    name: 'github',
    isConfigured(env) {
      return nonEmptyString(env?.OAUTH_GITHUB_CLIENT_ID) && nonEmptyString(env?.OAUTH_GITHUB_CLIENT_SECRET);
    },
    buildAuthorizationUrl({ env, redirectUri, state, codeChallenge }) {
      const url = new URL('https://github.com/login/oauth/authorize');
      url.searchParams.set('client_id', env.OAUTH_GITHUB_CLIENT_ID);
      url.searchParams.set('redirect_uri', redirectUri);
      url.searchParams.set('state', state);
      url.searchParams.set('scope', 'read:user');
      url.searchParams.set('code_challenge', codeChallenge);
      url.searchParams.set('code_challenge_method', 'S256');
      return url.toString();
    },
    async exchangeCode({ env, code, redirectUri, codeVerifier }) {
      const data = await postForm(doFetch, 'https://github.com/login/oauth/access_token', {
        client_id: env.OAUTH_GITHUB_CLIENT_ID,
        client_secret: env.OAUTH_GITHUB_CLIENT_SECRET,
        code,
        redirect_uri: redirectUri,
        code_verifier: codeVerifier,
      });
      const accessToken = assertAccessToken(data.access_token);
      const user = await getJson(doFetch, 'https://api.github.com/user', {
        Authorization: `Bearer ${accessToken}`,
        Accept: 'application/vnd.github+json',
        'User-Agent': 'ZFVoice-ControlPlane',
      });
      const id = user.id;
      if ((typeof id !== 'number' && typeof id !== 'string') || String(id).length === 0) {
        throw new OAuthProviderError('invalid_response');
      }
      return normalizeProviderProfile({
        subject: String(id),
        displayName: user.name || user.login || 'GitHub user',
        avatarUrl: user.avatar_url,
      });
    },
  };

  // Steam OpenID 2.0. Only a COMPLETE signed assertion that Steam itself
  // confirms through `check_authentication` is accepted; a bare `claimed_id`
  // URL (or any other unverified form) is rejected, i.e. the adapter fails
  // closed. On top of Steam's own verification the adapter checks that
  // `claimed_id` and `identity` are the same SteamID64 URL, that `return_to`,
  // `realm` and `op_endpoint` match the values this deployment expects, and
  // that the security-relevant fields are covered by `openid.signed`.
  //
  // Known limitation: the frozen v1 callback payload (`code` <= 512 chars, see
  // docs/contracts/schemas/requests.json) cannot carry a full OpenID assertion,
  // so the route rejects such payloads with `validation_error` before this
  // adapter runs. Steam login therefore stays disabled until the contract is
  // widened; the gap is recorded in docs/AGENT_TASKS.md (B-04).
  const steam = {
    name: 'steam',
    isConfigured(env) {
      return nonEmptyString(env?.OAUTH_STEAM_API_KEY);
    },
    buildAuthorizationUrl({ env, redirectUri, state }) {
      const url = new URL(STEAM_OPENID_ENDPOINT);
      url.searchParams.set('openid.ns', OPENID_NS);
      url.searchParams.set('openid.mode', 'checkid_setup');
      url.searchParams.set('openid.return_to', expectedSteamReturnTo(env, redirectUri, state));
      url.searchParams.set('openid.realm', expectedSteamRealm(env, redirectUri));
      url.searchParams.set('openid.identity', 'http://specs.openid.net/auth/2.0/identifier_select');
      url.searchParams.set('openid.claimed_id', 'http://specs.openid.net/auth/2.0/identifier_select');
      return url.toString();
    },
    async exchangeCode({ env, code, redirectUri, state }) {
      if (typeof code !== 'string' || code === '' || code.length > MAX_STEAM_ASSERTION_CHARS) {
        throw new OAuthProviderError('invalid_grant');
      }
      if (!code.includes('openid.signed=') || !code.includes('openid.sig=')) {
        // Fail closed: an unverified claimed_id must never authenticate.
        throw new OAuthProviderError('invalid_grant');
      }
      const assertion = new URLSearchParams(code);
      for (const field of STEAM_REQUIRED_ASSERTION_FIELDS) {
        if (!nonEmptyString(assertion.get(`openid.${field}`))) {
          throw new OAuthProviderError('invalid_grant');
        }
      }
      if (assertion.get('openid.ns') !== OPENID_NS) throw new OAuthProviderError('invalid_grant');
      if (assertion.get('openid.mode') !== 'id_res') throw new OAuthProviderError('invalid_grant');

      const signedFields = assertion
        .get('openid.signed')
        .split(',')
        .map((item) => item.trim())
        .filter((item) => item !== '');
      for (const field of STEAM_REQUIRED_SIGNED_FIELDS) {
        if (!signedFields.includes(field)) throw new OAuthProviderError('invalid_grant');
      }

      const claimedId = assertion.get('openid.claimed_id');
      const identity = assertion.get('openid.identity');
      const claimedMatch = STEAM_ID_URL_RE.exec(claimedId);
      const identityMatch = STEAM_ID_URL_RE.exec(identity);
      if (!claimedMatch || !identityMatch || claimedMatch[1] !== identityMatch[1]) {
        throw new OAuthProviderError('invalid_grant');
      }
      const steamId = claimedMatch[1];

      if (assertion.get('openid.op_endpoint') !== expectedSteamOpEndpoint(env)) {
        throw new OAuthProviderError('invalid_grant');
      }
      if (assertion.get('openid.realm') !== expectedSteamRealm(env, redirectUri)) {
        throw new OAuthProviderError('invalid_grant');
      }
      if (assertion.get('openid.return_to') !== expectedSteamReturnTo(env, redirectUri, state)) {
        throw new OAuthProviderError('invalid_grant');
      }
      const responseNonce = assertion.get('openid.response_nonce');
      if (responseNonce.length > 255) throw new OAuthProviderError('invalid_grant');

      // Authoritative verification: echo every openid.* parameter back to Steam
      // with mode=check_authentication.
      const verifyParams = new URLSearchParams();
      for (const [key, value] of assertion.entries()) {
        if (key.startsWith('openid.')) verifyParams.set(key, value);
      }
      verifyParams.set('openid.mode', 'check_authentication');
      const response = await providerFetch(doFetch, STEAM_OPENID_ENDPOINT, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/x-www-form-urlencoded',
          Accept: 'text/plain',
        },
        body: verifyParams.toString(),
      });
      if (response.status !== 200) throw new OAuthProviderError('invalid_grant');
      let text;
      try {
        text = await response.text();
      } catch {
        throw new OAuthProviderError('invalid_response');
      }
      if (typeof text !== 'string' || text.length > MAX_PROVIDER_RESPONSE_CHARS) {
        throw new OAuthProviderError('invalid_response');
      }
      if (!/^is_valid\s*:\s*true\s*$/m.test(text) || /^is_valid\s*:\s*false\s*$/m.test(text)) {
        throw new OAuthProviderError('invalid_grant');
      }

      const apiUrl = new URL('https://api.steampowered.com/ISteamUser/GetPlayerSummaries/v2/');
      apiUrl.searchParams.set('key', env.OAUTH_STEAM_API_KEY);
      apiUrl.searchParams.set('steamids', steamId);
      const data = await getJson(doFetch, apiUrl.toString(), {});
      const player = Array.isArray(data?.response?.players) ? data.response.players[0] : null;
      if (!player || String(player.steamid) !== steamId) {
        throw new OAuthProviderError('invalid_response');
      }
      return normalizeProviderProfile({
        subject: steamId,
        displayName: player.personaname || 'Steam user',
        avatarUrl: player.avatarfull,
      });
    },
  };

  return { google, github, steam };
}
