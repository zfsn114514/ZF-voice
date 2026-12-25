// Local OIDC ID token verification (RS256) built only on WebCrypto.
//
// Used by the Google OAuth adapter so that an `id_token` is never trusted on
// the basis of its decoded claims alone: the signature is verified against
// Google's JWKS before any claim is used to identify a user.
//
// Security notes:
//   - `alg` must be exactly `RS256`; `none`, `HS*` and any other value are
//     rejected (algorithm confusion). A missing signature segment is rejected.
//   - The JWK used for verification must be an RSA public key whose `use`/`alg`
//     (when present) are `sig`/`RS256`; the `kid` must exist in the JWKS.
//   - The JWKS is cached with a bounded TTL derived from `Cache-Control:
//     max-age` (clamped). An unknown `kid` triggers at most ONE forced refresh
//     per verification; a failed refresh fails closed (no retry loop).
//   - Fetch failures, non-200 responses, oversized bodies and malformed JWKS
//     documents all fail closed and never leak upstream text.
//   - Raw tokens, signatures and JWKS bodies are never included in error
//     messages.

import { base64UrlDecode } from './tokens.js';

export const GOOGLE_JWKS_URL = 'https://www.googleapis.com/oauth2/v3/certs';
export const GOOGLE_ISSUERS = Object.freeze(['https://accounts.google.com', 'accounts.google.com']);

const JWKS_TIMEOUT_MS = 10_000;
const MAX_JWKS_CHARS = 262_144;
const MAX_JWKS_KEYS = 32;
const MIN_JWKS_TTL_MS = 60_000;
const MAX_JWKS_TTL_MS = 24 * 60 * 60 * 1000;
const DEFAULT_JWKS_TTL_MS = 60 * 60 * 1000;
const DEFAULT_CLOCK_SKEW_SECONDS = 60;
const MAX_TOKEN_CHARS = 8192;
const BASE64URL_RE = /^[A-Za-z0-9_-]+$/;

/** Redacted verification failure. `kind` drives the OAuth error mapping. */
export class IdTokenError extends Error {
  constructor(kind, message = 'ID token verification failed') {
    super(message);
    this.name = 'IdTokenError';
    this.kind = kind;
  }
}

function decodeSegment(segment, what) {
  if (typeof segment !== 'string' || segment === '' || segment.length > MAX_TOKEN_CHARS) {
    throw new IdTokenError('invalid_grant', `ID token ${what} segment is missing or oversized`);
  }
  if (!BASE64URL_RE.test(segment)) {
    throw new IdTokenError('invalid_grant', `ID token ${what} segment is not base64url`);
  }
  let bytes;
  try {
    bytes = base64UrlDecode(segment);
  } catch {
    throw new IdTokenError('invalid_grant', `ID token ${what} segment is not base64url`);
  }
  let parsed;
  try {
    parsed = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
  } catch {
    throw new IdTokenError('invalid_grant', `ID token ${what} segment is not valid JSON`);
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new IdTokenError('invalid_grant', `ID token ${what} segment is not a JSON object`);
  }
  return parsed;
}

function isFiniteNumber(value) {
  return typeof value === 'number' && Number.isFinite(value);
}

function audienceMatches(aud, clientId) {
  if (typeof aud === 'string') return aud === clientId;
  if (Array.isArray(aud)) return aud.some((item) => typeof item === 'string' && item === clientId);
  return false;
}

function constantTimeEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const left = new TextEncoder().encode(a);
  const right = new TextEncoder().encode(b);
  if (left.length !== right.length) return false;
  let diff = 0;
  for (let i = 0; i < left.length; i += 1) diff |= left[i] ^ right[i];
  return diff === 0;
}

function parseMaxAgeMs(headerValue) {
  if (typeof headerValue !== 'string') return DEFAULT_JWKS_TTL_MS;
  const match = /(?:^|[\s,])max-age\s*=\s*"?(\d{1,9})"?/i.exec(headerValue);
  if (!match) return DEFAULT_JWKS_TTL_MS;
  const seconds = Number(match[1]);
  if (!Number.isFinite(seconds) || seconds <= 0) return DEFAULT_JWKS_TTL_MS;
  return Math.min(MAX_JWKS_TTL_MS, Math.max(MIN_JWKS_TTL_MS, seconds * 1000));
}

function normalizeJwk(entry) {
  if (entry === null || typeof entry !== 'object' || Array.isArray(entry)) return null;
  const { kid, kty, n, e } = entry;
  if (typeof kid !== 'string' || kid === '' || kid.length > 256) return null;
  if (kty !== 'RSA') return null;
  if (typeof n !== 'string' || n === '' || typeof e !== 'string' || e === '') return null;
  if (entry.use !== undefined && entry.use !== 'sig') return null;
  if (entry.alg !== undefined && entry.alg !== 'RS256') return null;
  // Only the fields WebCrypto needs are forwarded; unknown members are dropped.
  return { kid, kty: 'RSA', n, e, alg: 'RS256', ext: true };
}

async function fetchJwks(doFetch, url) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), JWKS_TIMEOUT_MS);
  let response;
  try {
    response = await doFetch(url, {
      method: 'GET',
      headers: { Accept: 'application/json' },
      signal: controller.signal,
      redirect: 'manual',
    });
  } catch (error) {
    if (error?.name === 'AbortError' || error?.code === 'ABORT_ERR') {
      throw new IdTokenError('timeout', 'JWKS request timed out');
    }
    throw new IdTokenError('unavailable', 'JWKS request failed');
  } finally {
    clearTimeout(timer);
  }
  if (!response || typeof response.status !== 'number') {
    throw new IdTokenError('invalid_response', 'JWKS response is malformed');
  }
  if (response.status >= 300 && response.status < 400) {
    throw new IdTokenError('invalid_response', 'JWKS response was a redirect');
  }
  if (response.status !== 200) {
    throw new IdTokenError('upstream', 'JWKS endpoint returned a non-200 status');
  }
  let text;
  try {
    text = await response.text();
  } catch {
    throw new IdTokenError('invalid_response', 'JWKS body could not be read');
  }
  if (typeof text !== 'string' || text.length === 0 || text.length > MAX_JWKS_CHARS) {
    throw new IdTokenError('invalid_response', 'JWKS body is empty or oversized');
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    throw new IdTokenError('invalid_response', 'JWKS body is not valid JSON');
  }
  if (parsed === null || typeof parsed !== 'object' || !Array.isArray(parsed.keys)) {
    throw new IdTokenError('invalid_response', 'JWKS document has no keys array');
  }
  if (parsed.keys.length === 0 || parsed.keys.length > MAX_JWKS_KEYS) {
    throw new IdTokenError('invalid_response', 'JWKS key count is out of range');
  }
  const keys = new Map();
  for (const entry of parsed.keys) {
    const jwk = normalizeJwk(entry);
    // Duplicate or unusable entries are ignored rather than trusted.
    if (jwk && !keys.has(jwk.kid)) keys.set(jwk.kid, jwk);
  }
  if (keys.size === 0) {
    throw new IdTokenError('invalid_response', 'JWKS document contains no usable RSA keys');
  }
  const ttlMs = parseMaxAgeMs(
    typeof response.headers?.get === 'function' ? response.headers.get('Cache-Control') : null,
  );
  return { keys, ttlMs };
}

/**
 * Creates a cached Google ID token verifier.
 *
 * @param {object} options
 * @param {(url: string, init?: object) => Promise<Response>} [options.fetchImpl]
 * @param {string} [options.jwksUrl] override for tests only
 * @param {() => number} [options.nowMs] clock in milliseconds
 * @param {number} [options.clockSkewSeconds] allowed exp/iat/nbf leeway
 */
export function createGoogleIdTokenVerifier({
  fetchImpl,
  jwksUrl = GOOGLE_JWKS_URL,
  nowMs = () => Date.now(),
  clockSkewSeconds = DEFAULT_CLOCK_SKEW_SECONDS,
} = {}) {
  const doFetch = typeof fetchImpl === 'function' ? fetchImpl : (...args) => fetch(...args);
  if (typeof jwksUrl !== 'string' || !/^https:\/\/[^\s]+$/.test(jwksUrl)) {
    throw new TypeError('jwksUrl must be an https URL');
  }
  let cache = null; // { keys: Map<kid, jwk>, expiresAtMs }

  async function loadKeys(forceRefresh) {
    const now = nowMs();
    if (!forceRefresh && cache && cache.expiresAtMs > now) return cache.keys;
    const { keys, ttlMs } = await fetchJwks(doFetch, jwksUrl);
    cache = { keys, expiresAtMs: nowMs() + ttlMs };
    return keys;
  }

  async function resolveJwk(kid) {
    const cached = await loadKeys(false);
    const hit = cached.get(kid);
    if (hit) return hit;
    // Unknown kid: refresh at most once, then fail closed.
    const refreshed = await loadKeys(true);
    const jwk = refreshed.get(kid);
    if (!jwk) throw new IdTokenError('invalid_grant', 'ID token kid is not present in the JWKS');
    return jwk;
  }

  /**
   * Verifies an ID token and returns its claims.
   *
   * @param {object} params
   * @param {string} params.idToken raw compact JWT
   * @param {string} params.clientId expected `aud` / `azp`
   * @param {string} params.nonce expected OIDC nonce (required)
   * @returns {Promise<object>} verified claims
   */
  async function verifyIdToken({ idToken, clientId, nonce }) {
    if (typeof idToken !== 'string' || idToken.length === 0 || idToken.length > MAX_TOKEN_CHARS) {
      throw new IdTokenError('invalid_grant', 'ID token is missing or oversized');
    }
    if (typeof clientId !== 'string' || clientId === '') {
      throw new IdTokenError('invalid_response', 'Google client id is not configured');
    }
    if (typeof nonce !== 'string' || nonce === '') {
      throw new IdTokenError('invalid_grant', 'ID token nonce is required');
    }
    const parts = idToken.split('.');
    if (parts.length !== 3) {
      throw new IdTokenError('invalid_grant', 'ID token must have three segments');
    }
    const [headerSegment, payloadSegment, signatureSegment] = parts;
    if (typeof signatureSegment !== 'string' || signatureSegment === '') {
      throw new IdTokenError('invalid_grant', 'ID token signature segment is missing');
    }
    if (!BASE64URL_RE.test(signatureSegment) || signatureSegment.length > MAX_TOKEN_CHARS) {
      throw new IdTokenError('invalid_grant', 'ID token signature segment is not base64url');
    }

    const header = decodeSegment(headerSegment, 'header');
    if (header.alg !== 'RS256') {
      throw new IdTokenError('invalid_grant', 'ID token alg must be RS256');
    }
    if (header.typ !== undefined && header.typ !== 'JWT') {
      throw new IdTokenError('invalid_grant', 'ID token typ must be JWT');
    }
    if (typeof header.kid !== 'string' || header.kid === '' || header.kid.length > 256) {
      throw new IdTokenError('invalid_grant', 'ID token kid is missing');
    }
    if (header.crit !== undefined) {
      throw new IdTokenError('invalid_grant', 'ID token crit headers are not supported');
    }

    const claims = decodeSegment(payloadSegment, 'payload');

    // Signature first: nothing below may trust unverified claims.
    const jwk = await resolveJwk(header.kid);
    let key;
    try {
      key = await crypto.subtle.importKey(
        'jwk',
        jwk,
        { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' },
        false,
        ['verify'],
      );
    } catch {
      throw new IdTokenError('invalid_grant', 'JWKS key could not be imported');
    }
    const signingInput = new TextEncoder().encode(`${headerSegment}.${payloadSegment}`);
    let signatureBytes;
    try {
      signatureBytes = base64UrlDecode(signatureSegment);
    } catch {
      throw new IdTokenError('invalid_grant', 'ID token signature segment is not base64url');
    }
    let signatureValid = false;
    try {
      signatureValid = await crypto.subtle.verify('RSASSA-PKCS1-v1_5', key, signatureBytes, signingInput);
    } catch {
      throw new IdTokenError('invalid_grant', 'ID token signature could not be verified');
    }
    if (signatureValid !== true) {
      throw new IdTokenError('invalid_grant', 'ID token signature is invalid');
    }

    // Claim checks (only reached for a verified signature).
    const nowSeconds = Math.floor(nowMs() / 1000);
    const skew = Number.isFinite(clockSkewSeconds) ? clockSkewSeconds : DEFAULT_CLOCK_SKEW_SECONDS;

    if (typeof claims.iss !== 'string' || !GOOGLE_ISSUERS.includes(claims.iss)) {
      throw new IdTokenError('invalid_grant', 'ID token issuer is not Google');
    }
    if (!audienceMatches(claims.aud, clientId)) {
      throw new IdTokenError('invalid_grant', 'ID token audience does not match the client id');
    }
    if (claims.azp !== undefined && claims.azp !== clientId) {
      throw new IdTokenError('invalid_grant', 'ID token azp does not match the client id');
    }
    if (!isFiniteNumber(claims.exp)) {
      throw new IdTokenError('invalid_grant', 'ID token exp is missing or not a number');
    }
    if (nowSeconds > claims.exp + skew) {
      throw new IdTokenError('invalid_grant', 'ID token has expired');
    }
    if (!isFiniteNumber(claims.iat)) {
      throw new IdTokenError('invalid_grant', 'ID token iat is missing or not a number');
    }
    if (claims.iat > nowSeconds + skew) {
      throw new IdTokenError('invalid_grant', 'ID token iat is in the future');
    }
    if (claims.iat < claims.exp - 24 * 60 * 60) {
      throw new IdTokenError('invalid_grant', 'ID token lifetime is implausible');
    }
    if (claims.nbf !== undefined) {
      if (!isFiniteNumber(claims.nbf)) {
        throw new IdTokenError('invalid_grant', 'ID token nbf is not a number');
      }
      if (claims.nbf > nowSeconds + skew) {
        throw new IdTokenError('invalid_grant', 'ID token is not yet valid');
      }
    }
    if (typeof claims.nonce !== 'string' || !constantTimeEqual(claims.nonce, nonce)) {
      throw new IdTokenError('invalid_grant', 'ID token nonce does not match');
    }
    if (typeof claims.sub !== 'string' || claims.sub === '' || claims.sub.length > 255) {
      throw new IdTokenError('invalid_grant', 'ID token sub is missing or invalid');
    }
    if (claims.email_verified !== undefined && typeof claims.email_verified !== 'boolean') {
      throw new IdTokenError('invalid_grant', 'ID token email_verified is not a boolean');
    }

    return claims;
  }

  return {
    jwksUrl,
    verifyIdToken,
    /** Test/diagnostic helper: drops the cached JWKS. */
    resetCache() {
      cache = null;
    },
  };
}
