// Token, UUIDv7 and hashing helpers built only on Web APIs available in both
// Cloudflare Workers and Node 22 (globalThis.crypto, TextEncoder, btoa).

import { ApiError } from '../http/errors.js';

const UUID7_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

/** Generates an RFC 9562 UUIDv7 (48-bit Unix ms timestamp + 74 random bits). */
export function uuidv7(nowMs = Date.now()) {
  if (!Number.isFinite(nowMs) || nowMs < 0 || nowMs > Number.MAX_SAFE_INTEGER) {
    throw new TypeError('uuidv7 requires a valid millisecond timestamp');
  }
  const bytes = new Uint8Array(16);
  crypto.getRandomValues(bytes);
  const ts = BigInt(Math.trunc(nowMs));
  bytes[0] = Number((ts >> 40n) & 0xffn);
  bytes[1] = Number((ts >> 32n) & 0xffn);
  bytes[2] = Number((ts >> 24n) & 0xffn);
  bytes[3] = Number((ts >> 16n) & 0xffn);
  bytes[4] = Number((ts >> 8n) & 0xffn);
  bytes[5] = Number(ts & 0xffn);
  // version 7 in the high nibble of byte 6; variant 10 in the high bits of byte 8.
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

export function isUuid7(value) {
  return typeof value === 'string' && UUID7_RE.test(value);
}

function base64UrlEncode(bytes) {
  let binary = '';
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function base64UrlDecode(text) {
  const padded = text.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (text.length % 4)) % 4);
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

export { base64UrlEncode, base64UrlDecode };

/** Opaque bearer token: 32 random bytes, base64url (43 chars, no padding). */
export function randomToken(byteLength = 32) {
  if (!Number.isInteger(byteLength) || byteLength < 16 || byteLength > 256) {
    throw new TypeError('randomToken byteLength must be between 16 and 256');
  }
  const bytes = new Uint8Array(byteLength);
  crypto.getRandomValues(bytes);
  return base64UrlEncode(bytes);
}

/** Lowercase hex SHA-256 of a string or byte buffer. Tokens are never stored raw. */
export async function sha256Hex(input) {
  const data = typeof input === 'string' ? new TextEncoder().encode(input) : input;
  const digest = await crypto.subtle.digest('SHA-256', data);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
}

const BEARER_RE = /^Bearer ([A-Za-z0-9\-._~+/]+=*)$/;

/**
 * Extracts a bearer token. Returns null when absent; throws `unauthorized`
 * when the header is present but malformed (scheme other than Bearer).
 */
export function bearerToken(request, { errorCode = 'unauthorized' } = {}) {
  const header = request.headers.get('Authorization');
  if (header === null) return null;
  const trimmed = header.trim();
  if (trimmed === '') return null;
  const match = BEARER_RE.exec(trimmed);
  if (!match) {
    throw new ApiError(errorCode, 'Malformed Authorization header');
  }
  const token = match[1];
  if (token.length < 16 || token.length > 4096) {
    throw new ApiError(errorCode, 'Malformed Authorization header');
  }
  return token;
}

/** Requires a bearer token; missing credentials also raise the given error code. */
export function requireBearer(request, { errorCode = 'unauthorized' } = {}) {
  const token = bearerToken(request, { errorCode });
  if (token === null) {
    throw new ApiError(errorCode, 'Authentication required');
  }
  return token;
}
