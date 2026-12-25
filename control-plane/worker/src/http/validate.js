// Request parsing and validation helpers shared by all domain routes.
// Every helper throws an ApiError with a contract error code on failure.

import { ApiError } from './errors.js';

export const UUID7_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
export const RFC3339_UTC_RE = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$/;
export const SHA256_HEX_RE = /^[0-9a-f]{64}$/;
export const CURSOR_RE = /^[A-Za-z0-9_-]{4,2048}$/;
export const BASE64URL_RE = /^[A-Za-z0-9_-]+$/;

export const LIMITS = Object.freeze({
  defaultPageLimit: 20,
  maxPageLimit: 100,
  maxAttachmentBytes: 5_000_000_000,
  defaultChunkBytes: 8_388_608,
  minChunkBytes: 1_048_576,
  maxChunkBytes: 16_777_216,
  maxMessageChars: 500,
  livekitTokenDefaultTtlSeconds: 600,
  livekitTokenMaxTtlSeconds: 900,
  idempotencyTtlSeconds: 86_400,
});

export function isUuid7(value) {
  return typeof value === 'string' && UUID7_RE.test(value);
}

export function isRfc3339Utc(value) {
  return typeof value === 'string' && RFC3339_UTC_RE.test(value);
}

export function assertUuid7(value, field) {
  if (!isUuid7(value)) {
    throw ApiError.validation(field, 'must be a lowercase UUIDv7 string');
  }
  return value;
}

export function assertRfc3339Utc(value, field) {
  if (!isRfc3339Utc(value)) {
    throw ApiError.validation(field, 'must be an RFC3339 UTC timestamp ending with Z');
  }
  return value;
}

export function assertString(value, field, { min = 1, max = 256, pattern, trim = false } = {}) {
  if (typeof value !== 'string') {
    throw ApiError.validation(field, 'must be a string');
  }
  const text = trim ? value.trim() : value;
  if (text.length < min) {
    throw ApiError.validation(field, `must be at least ${min} characters`);
  }
  if (text.length > max) {
    throw ApiError.validation(field, `must be at most ${max} characters`);
  }
  if (pattern && !pattern.test(text)) {
    throw ApiError.validation(field, 'has an invalid format');
  }
  return text;
}

export function assertEnum(value, field, allowed) {
  if (!allowed.includes(value)) {
    throw ApiError.validation(field, `must be one of: ${allowed.join(', ')}`);
  }
  return value;
}

export function assertInteger(value, field, { min = Number.MIN_SAFE_INTEGER, max = Number.MAX_SAFE_INTEGER } = {}) {
  if (typeof value !== 'number' || !Number.isSafeInteger(value)) {
    throw ApiError.validation(field, 'must be an integer');
  }
  if (value < min || value > max) {
    throw ApiError.validation(field, `must be between ${min} and ${max}`);
  }
  return value;
}

export function assertBoolean(value, field) {
  if (typeof value !== 'boolean') {
    throw ApiError.validation(field, 'must be a boolean');
  }
  return value;
}

export function assertPlainObject(value, field = 'body') {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    throw ApiError.validation(field, 'must be a JSON object');
  }
  return value;
}

/** Rejects unknown keys so contract drift fails loudly during tests/development. */
export function assertKnownKeys(object, field, allowedKeys) {
  assertPlainObject(object, field);
  for (const key of Object.keys(object)) {
    if (!allowedKeys.includes(key)) {
      throw ApiError.validation(`${field}.${key}`, 'is not a known field');
    }
  }
  return object;
}

export function assertArray(value, field, { min = 0, max = 10_000 } = {}) {
  if (!Array.isArray(value)) {
    throw ApiError.validation(field, 'must be an array');
  }
  if (value.length < min || value.length > max) {
    throw ApiError.validation(field, `must contain between ${min} and ${max} items`);
  }
  return value;
}

/** Parses `cursor` + `limit` query parameters per contract §1.7. */
export function parsePagination(url, { defaultLimit = LIMITS.defaultPageLimit, maxLimit = LIMITS.maxPageLimit } = {}) {
  let limit = defaultLimit;
  const rawLimit = url.searchParams.get('limit');
  if (rawLimit !== null) {
    if (!/^[0-9]+$/.test(rawLimit)) {
      throw ApiError.validation('query.limit', 'must be a positive integer');
    }
    limit = Number(rawLimit);
    if (!Number.isSafeInteger(limit) || limit < 1 || limit > maxLimit) {
      throw ApiError.validation('query.limit', `must be between 1 and ${maxLimit}`);
    }
  }
  const cursor = url.searchParams.get('cursor');
  if (cursor !== null && !CURSOR_RE.test(cursor)) {
    throw ApiError.validation('query.cursor', 'is not a valid cursor');
  }
  return { limit, cursor };
}

/** Validates the `Idempotency-Key` header (UUIDv7) per contract §1.8. */
export function requireIdempotencyKey(request) {
  const key = request.headers.get('Idempotency-Key');
  if (key === null || key.trim() === '') {
    throw new ApiError('bad_request', 'Idempotency-Key header is required', {
      details: { field: 'header.Idempotency-Key' },
    });
  }
  if (!isUuid7(key)) {
    throw new ApiError('bad_request', 'Idempotency-Key header must be a UUIDv7', {
      details: { field: 'header.Idempotency-Key' },
    });
  }
  return key;
}

/**
 * Reads the request body as UTF-8 text with a hard byte limit. Never buffers
 * more than maxBytes regardless of a missing or lying Content-Length header.
 */
export async function readBodyText(request, { maxBytes = 1_048_576 } = {}) {
  const declared = request.headers.get('content-length');
  if (declared !== null) {
    const n = Number(declared);
    if (Number.isFinite(n) && n > maxBytes) {
      throw new ApiError('payload_too_large', `Request body exceeds ${maxBytes} bytes`);
    }
  }
  if (!request.body) return '';
  const reader = request.body.getReader();
  const chunks = [];
  let received = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    received += value.byteLength;
    if (received > maxBytes) {
      try {
        await reader.cancel();
      } catch {
        // ignore cancel failures; the request is rejected regardless
      }
      throw new ApiError('payload_too_large', `Request body exceeds ${maxBytes} bytes`);
    }
    chunks.push(value);
  }
  if (received === 0) return '';
  const bytes = new Uint8Array(received);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder('utf-8', { fatal: true }).decode(bytes);
}

/**
 * Reads and parses a JSON request body. Empty bodies resolve to `{}` for
 * object payloads; callers that accept arrays pass `allowArray`.
 */
export async function readJsonBody(request, { maxBytes = 1_048_576, allowArray = false } = {}) {
  const { value } = await readJsonBodyWithRaw(request, { maxBytes, allowArray });
  return value;
}

/** Same as readJsonBody but also returns the raw text (used for idempotency hashing). */
export async function readJsonBodyWithRaw(request, { maxBytes = 1_048_576, allowArray = false } = {}) {
  let raw;
  try {
    raw = await readBodyText(request, { maxBytes });
  } catch (err) {
    if (err instanceof ApiError) throw err;
    throw new ApiError('bad_request', 'Request body is not valid UTF-8');
  }
  if (raw.trim() === '') {
    return { value: allowArray ? [] : {}, raw: '' };
  }
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    throw new ApiError('bad_request', 'Request body is not valid JSON');
  }
  if (allowArray) {
    if (!Array.isArray(parsed)) throw ApiError.validation('body', 'must be a JSON array');
  } else if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw ApiError.validation('body', 'must be a JSON object');
  }
  return { value: parsed, raw };
}

/** Parses an integer path segment strictly (no leading +, spaces or decimals). */
export function parsePathInteger(value, field, { min = 0, max = Number.MAX_SAFE_INTEGER } = {}) {
  if (typeof value !== 'string' || !/^(0|[1-9][0-9]{0,9})$/.test(value)) {
    throw ApiError.validation(field, 'must be a non-negative integer');
  }
  return assertInteger(Number(value), field, { min, max });
}
