// LiveKit RoomService admin client for best-effort media revocation.
//
// When an owner/admin kicks, bans, mutes or unmutes a member, the control plane
// revokes the participant's existing LiveKit media connection instead of waiting
// for the token TTL to expire.
//
// Reliability contract (C-03):
//   - Channel-driven: room names are built from the server's active channels by
//     the caller; this client never calls ListRooms (that RPC needs a broader
//     grant this token does not carry and returns 401 on self-hosted instances).
//   - Every call is best-effort: missing credentials / unconfigured endpoint,
//     404s (room or participant already gone), timeouts and network errors never
//     fail the control-plane action; the outcome is reported as
//     `applied | skipped | failed` for audit (no tokens, secrets or raw upstream
//     text are recorded).
//   - fetch is injectable for tests; production uses the global fetch.
//
// Twirp RPCs (livekit.RoomService):
//   RemoveParticipant  body { room, identity }
//   UpdateParticipant  body { room, identity, permission: { canPublish, ... } }

import { readLiveKitCredentials } from './auth/livekit.js';
import { base64UrlEncode } from './auth/tokens.js';

const ADMIN_TOKEN_TTL_SECONDS = 60;
export const REQUEST_TIMEOUT_MS = 5000;
const ADMIN_SUBJECT = 'zfvoice-control-plane';
const SERVICE_PATH = '/twirp/livekit.RoomService';

export const REVOCATION_STATUS = Object.freeze({
  APPLIED: 'applied',
  SKIPPED: 'skipped',
  FAILED: 'failed',
});

function encodeJson(value) {
  return base64UrlEncode(new TextEncoder().encode(JSON.stringify(value)));
}

/**
 * Signs a short-lived per-room LiveKit admin token (HS256 JWT).
 *
 * @param {object} options
 * @param {string} options.apiKey LiveKit API key (JWT iss)
 * @param {string} options.apiSecret LiveKit API secret (>= 16 chars)
 * @param {string} options.roomName room the admin token grants
 * @param {Date} [options.now]
 * @returns {Promise<string>} compact JWT
 */
export async function signAdminToken({ apiKey, apiSecret, roomName, now = new Date() }) {
  const issuedAt = Math.floor(now.getTime() / 1000);
  const exp = issuedAt + ADMIN_TOKEN_TTL_SECONDS;
  const header = { alg: 'HS256', typ: 'JWT' };
  const payload = {
    iss: apiKey,
    sub: ADMIN_SUBJECT,
    nbf: issuedAt,
    exp,
    video: {
      roomAdmin: true,
      room: roomName,
      roomJoin: true,
    },
    jti: crypto.randomUUID(),
  };
  const signingInput = `${encodeJson(header)}.${encodeJson(payload)}`;
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(apiSecret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(signingInput));
  return `${signingInput}.${base64UrlEncode(new Uint8Array(signature))}`;
}

/**
 * Derives the HTTPS Twirp base URL from a LiveKit wss URL.
 * Returns null for missing/invalid input; never throws on parsing failure.
 */
export function httpBaseFromWss(wssUrl) {
  if (typeof wssUrl !== 'string' || wssUrl.trim() === '') return null;
  let url;
  try {
    url = new URL(wssUrl);
  } catch {
    return null;
  }
  const scheme = url.protocol === 'wss:' ? 'https:' : url.protocol === 'ws:' ? 'http:' : url.protocol;
  return `${scheme}//${url.host}`.replace(/\/+$/, '');
}

function classifyError(error) {
  if (error?.name === 'AbortError') return 'timeout';
  if (Number.isInteger(error?.status)) return `http_${error.status}`;
  return 'request_failed';
}

async function twirpCall({ fetch, baseUrl, token, method, body, timeoutMs }) {
  const url = `${baseUrl}${SERVICE_PATH}/${method}`;
  const controller = typeof AbortSignal?.timeout === 'function' ? AbortSignal.timeout(timeoutMs) : null;
  const response = await fetch(url, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify(body ?? {}),
    signal: controller,
  });
  // 404 (room / participant already gone) is a benign no-op, not a revocation failure.
  if (response.status === 404) return {};
  if (!response.ok) {
    const error = new Error(`twirp ${method} returned ${response.status}`);
    error.status = response.status;
    throw error;
  }
  const text = await response.text();
  return text === '' ? {} : JSON.parse(text);
}

/**
 * Builds the LiveKit admin client.
 * @param {object} [options]
 * @param {typeof fetch} [options.fetch] injectable fetch (defaults to global)
 * @param {number} [options.timeoutMs] per-request timeout
 */
export function createLiveKitAdmin({ fetch = globalThis.fetch, timeoutMs = REQUEST_TIMEOUT_MS } = {}) {
  /** Returns a skip reason when credentials/endpoint are unavailable, else null. */
  function resolveSkip(env, livekitUrl) {
    let credentials;
    try {
      credentials = readLiveKitCredentials(env);
    } catch {
      return 'credentials_or_endpoint';
    }
    if (!httpBaseFromWss(livekitUrl)) return 'credentials_or_endpoint';
    return null;
  }

  async function callRoom({ env, livekitUrl, room, method, body }) {
    const credentials = readLiveKitCredentials(env);
    const baseUrl = httpBaseFromWss(livekitUrl);
    const token = await signAdminToken({
      apiKey: credentials.apiKey,
      apiSecret: credentials.apiSecret,
      roomName: room,
    });
    return twirpCall({ fetch, baseUrl, token, method, body: { room, ...body }, timeoutMs });
  }

  /** Removes the participant from every given room; per-room 404s are benign. */
  async function kick({ env, livekitUrl, rooms, identity }) {
    const skip = resolveSkip(env, livekitUrl);
    if (skip) return { status: REVOCATION_STATUS.SKIPPED, reason: skip, rooms: 0 };
    if (!rooms || rooms.length === 0) {
      return { status: REVOCATION_STATUS.SKIPPED, reason: 'no_active_channels', rooms: 0 };
    }
    let failed = 0;
    let lastReason = null;
    for (const room of rooms) {
      try {
        await callRoom({ env, livekitUrl, room, method: 'RemoveParticipant', body: { identity } });
      } catch (error) {
        if (error?.status !== 404) {
          failed += 1;
          lastReason = classifyError(error);
        }
      }
    }
    return failed === 0
      ? { status: REVOCATION_STATUS.APPLIED, reason: 'rooms_removed', rooms: rooms.length }
      : { status: REVOCATION_STATUS.FAILED, reason: lastReason ?? 'partial_failure', rooms: rooms.length, failed };
  }

  /** Sets canPublish on every given room; per-room 404s are benign. */
  async function setPublishPermission({ env, livekitUrl, rooms, identity, canPublish }) {
    const skip = resolveSkip(env, livekitUrl);
    if (skip) return { status: REVOCATION_STATUS.SKIPPED, reason: skip, rooms: 0 };
    if (!rooms || rooms.length === 0) {
      return { status: REVOCATION_STATUS.SKIPPED, reason: 'no_active_channels', rooms: 0 };
    }
    let failed = 0;
    let lastReason = null;
    for (const room of rooms) {
      try {
        await callRoom({
          env,
          livekitUrl,
          room,
          method: 'UpdateParticipant',
          body: {
            identity,
            permission: {
              canPublish: Boolean(canPublish),
              canSubscribe: true,
              canPublishData: false,
              hidden: false,
              recorder: false,
            },
          },
        });
      } catch (error) {
        if (error?.status !== 404) {
          failed += 1;
          lastReason = classifyError(error);
        }
      }
    }
    return failed === 0
      ? { status: REVOCATION_STATUS.APPLIED, reason: 'permission_updated', rooms: rooms.length }
      : { status: REVOCATION_STATUS.FAILED, reason: lastReason ?? 'partial_failure', rooms: rooms.length, failed };
  }

  return {
    kick,
    setPublishPermission,
  };
}
