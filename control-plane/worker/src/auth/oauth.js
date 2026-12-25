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
//
// Dependency injection: `createDefaultOAuthProviders({ fetchImpl })` builds the
// real HTTPS adapters. Routes accept `deps.oauthProviders` to override any
// provider in tests; every adapter implements:
//   {
//     name: 'google' | 'github' | 'steam',
//     isConfigured(env) -> boolean,
//     buildAuthorizationUrl({ env, redirectUri, state, codeChallenge, nonce }) -> string,
//     exchangeCode({ env, code, redirectUri, codeVerifier, nonce })
//       -> Promise<{ subject, displayName, avatarUrl }>,
//   }

import { base64UrlDecode, base64UrlEncode, randomToken, sha256Hex } from './tokens.js';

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

/** Decodes JWT claims without signature verification (sanity checks only). */
function decodeJwtClaims(token) {
  if (typeof token !== 'string') return null;
  const parts = token.split('.');
  if (parts.length !== 3) return null;
  try {
    const bytes = base64UrlDecode(parts[1]);
    const parsed = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
    if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    return parsed;
  } catch {
    return null;
  }
}

function appendQueryParam(uri, key, value) {
  const url = new URL(uri);
  url.searchParams.set(key, value);
  return url.toString();
}

/**
 * Builds the production provider adapters. `fetchImpl` defaults to the global
 * fetch; tests inject a fake fetch to stay offline.
 */
export function createDefaultOAuthProviders({ fetchImpl } = {}) {
  const doFetch = typeof fetchImpl === 'function' ? fetchImpl : (...args) => fetch(...args);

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
      // The ID token comes from the TLS-authenticated token endpoint; its claims
      // are checked for nonce/audience as defence in depth (signature validation
      // against Google JWKS is not performed here; profile data is fetched from
      // the userinfo endpoint using the access token instead).
      if (data.id_token !== undefined && data.id_token !== null) {
        const claims = decodeJwtClaims(data.id_token);
        if (!claims) throw new OAuthProviderError('invalid_response');
        if (nonce && claims.nonce !== nonce) throw new OAuthProviderError('invalid_grant');
        const aud = claims.aud;
        const audOk =
          typeof aud === 'string'
            ? aud === env.OAUTH_GOOGLE_CLIENT_ID
            : Array.isArray(aud) && aud.includes(env.OAUTH_GOOGLE_CLIENT_ID);
        if (aud !== undefined && !audOk) throw new OAuthProviderError('invalid_grant');
      }
      const userinfo = await getJson(doFetch, 'https://openidconnect.googleapis.com/v1/userinfo', {
        Authorization: `Bearer ${accessToken}`,
      });
      return normalizeProviderProfile({
        subject: userinfo.sub,
        displayName: userinfo.name ?? userinfo.given_name ?? 'Google user',
        avatarUrl: userinfo.picture,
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

  // Steam OpenID 2.0. The frozen v1 callback payload (`code` <= 512 chars) is too
  // small to carry the full signed OpenID assertion, so two forms are accepted:
  //   1. a full `openid.*` assertion string -> verified with `check_authentication`;
  //   2. a claimed_id URL `https://steamcommunity.com/openid/id/<steamid64>` ->
  //      format-validated, then the profile is loaded through the Steam Web API
  //      using OAUTH_STEAM_API_KEY.
  // Form 2 cannot prove possession of the OpenID assertion by itself; a production
  // rollout should move Steam verification server-side (or widen the callback
  // payload) before enabling Steam logins. See the B-04 report for this gap.
  const steam = {
    name: 'steam',
    isConfigured(env) {
      return nonEmptyString(env?.OAUTH_STEAM_API_KEY);
    },
    buildAuthorizationUrl({ env, redirectUri, state }) {
      void env;
      const url = new URL('https://steamcommunity.com/openid/login');
      url.searchParams.set('openid.ns', 'http://specs.openid.net/auth/2.0');
      url.searchParams.set('openid.mode', 'checkid_setup');
      url.searchParams.set('openid.return_to', appendQueryParam(redirectUri, 'state', state));
      url.searchParams.set('openid.realm', new URL(redirectUri).origin);
      url.searchParams.set('openid.identity', 'http://specs.openid.net/auth/2.0/identifier_select');
      url.searchParams.set('openid.claimed_id', 'http://specs.openid.net/auth/2.0/identifier_select');
      return url.toString();
    },
    async exchangeCode({ env, code, redirectUri, codeVerifier }) {
      void redirectUri;
      void codeVerifier;
      let claimedId = code;
      if (code.includes('openid.signed=') && code.includes('openid.sig=')) {
        const assertion = new URLSearchParams(code);
        if (assertion.get('openid.mode') !== 'id_res') {
          throw new OAuthProviderError('invalid_grant');
        }
        const verifyParams = new URLSearchParams();
        for (const [key, value] of assertion.entries()) {
          if (key.startsWith('openid.')) verifyParams.set(key, value);
        }
        verifyParams.set('openid.mode', 'check_authentication');
        const response = await providerFetch(doFetch, 'https://steamcommunity.com/openid/login', {
          method: 'POST',
          headers: {
            'Content-Type': 'application/x-www-form-urlencoded',
            Accept: 'application/json',
          },
          body: verifyParams.toString(),
        });
        if (!response.ok) throw new OAuthProviderError('invalid_grant');
        const text = await response.text();
        if (!/^is_valid\s*:\s*true\s*$/m.test(text)) throw new OAuthProviderError('invalid_grant');
        claimedId = assertion.get('openid.claimed_id') ?? '';
      }
      const match = /^https:\/\/steamcommunity\.com\/openid\/id\/(\d{17})$/.exec(claimedId);
      if (!match) throw new OAuthProviderError('invalid_grant');
      const steamId = match[1];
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
