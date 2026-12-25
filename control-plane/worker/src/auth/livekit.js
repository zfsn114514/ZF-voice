// LiveKit JWT signing helper (HS256 with the server's LiveKit API key/secret).
// Tokens are short-lived (default 600s, hard max 900s) and bound to room +
// identity + capabilities per contract §1.13 and §2.5.
//
// The API key/secret must come from Worker secrets/env (never committed).

import { ApiError } from '../http/errors.js';
import { base64UrlEncode } from './tokens.js';

export const DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS = 600;
export const MAX_LIVEKIT_TOKEN_TTL_SECONDS = 900;

/** Canonical LiveKit room name for a channel, e.g. srv-<serverId>-chn-<channelId>. */
export function liveKitRoomName(serverId, channelId) {
  return `srv-${serverId}-chn-${channelId}`;
}

/** Reads LiveKit signing credentials from the Worker env; throws 503 when absent. */
export function readLiveKitCredentials(env) {
  const apiKey = typeof env?.LIVEKIT_API_KEY === 'string' ? env.LIVEKIT_API_KEY.trim() : '';
  const apiSecret = typeof env?.LIVEKIT_API_SECRET === 'string' ? env.LIVEKIT_API_SECRET.trim() : '';
  if (apiKey.length < 3 || apiSecret.length < 16) {
    throw new ApiError('service_unavailable', 'LiveKit signing is not configured');
  }
  return { apiKey, apiSecret };
}

function assertTokenPart(name, value, maxLength, minLength = 1) {
  if (typeof value !== 'string' || value.length < minLength || value.length > maxLength) {
    throw new TypeError(`${name} must be a string of ${minLength}..${maxLength} characters`);
  }
}

/**
 * Signs a LiveKit access token.
 *
 * @param {object} options
 * @param {string} options.apiKey LiveKit API key (JWT iss)
 * @param {string} options.apiSecret LiveKit API secret (>= 16 chars)
 * @param {string} options.identity participant identity (1..128 chars)
 * @param {string} [options.name] display name
 * @param {string} options.roomName LiveKit room name (1..128 chars)
 * @param {boolean} options.canPublish
 * @param {boolean} options.canSubscribe
 * @param {boolean} [options.canPublishData]
 * @param {number} [options.ttlSeconds] 1..900, default 600
 * @param {Date} [options.now]
 * @param {object} [options.metadata] optional redacted JSON metadata (no secrets)
 * @returns {Promise<{token: string, expiresAt: string, ttlSeconds: number}>}
 */
export async function signLiveKitToken(options) {
  const {
    apiKey,
    apiSecret,
    identity,
    name,
    roomName,
    canPublish,
    canSubscribe,
    canPublishData = false,
    ttlSeconds = DEFAULT_LIVEKIT_TOKEN_TTL_SECONDS,
    now = new Date(),
    metadata,
  } = options ?? {};

  assertTokenPart('apiKey', apiKey, 128, 3);
  assertTokenPart('apiSecret', apiSecret, 512, 16);
  assertTokenPart('identity', identity, 128);
  assertTokenPart('roomName', roomName, 128);
  if (!Number.isInteger(ttlSeconds) || ttlSeconds < 1 || ttlSeconds > MAX_LIVEKIT_TOKEN_TTL_SECONDS) {
    throw new TypeError(`ttlSeconds must be an integer between 1 and ${MAX_LIVEKIT_TOKEN_TTL_SECONDS}`);
  }
  const issuedAt = Math.floor(now.getTime() / 1000);
  const exp = issuedAt + ttlSeconds;

  const header = { alg: 'HS256', typ: 'JWT' };
  const payload = {
    iss: apiKey,
    sub: identity,
    nbf: issuedAt,
    exp,
    video: {
      roomJoin: true,
      room: roomName,
      canPublish: Boolean(canPublish),
      canSubscribe: Boolean(canSubscribe),
      canPublishData: Boolean(canPublishData),
    },
  };
  if (typeof name === 'string' && name.length > 0) payload.name = name.slice(0, 128);
  if (metadata !== undefined) payload.metadata = JSON.stringify(metadata);
  payload.jti = crypto.randomUUID();

  const encoder = new TextEncoder();
  const signingInput = `${base64UrlEncode(encoder.encode(JSON.stringify(header)))}.${base64UrlEncode(encoder.encode(JSON.stringify(payload)))}`;
  const key = await crypto.subtle.importKey(
    'raw',
    encoder.encode(apiSecret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign('HMAC', key, encoder.encode(signingInput));
  const token = `${signingInput}.${base64UrlEncode(new Uint8Array(signature))}`;
  return {
    token,
    ttlSeconds,
    expiresAt: new Date(exp * 1000).toISOString(),
  };
}
