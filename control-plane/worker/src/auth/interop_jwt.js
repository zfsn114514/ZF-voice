// 站点 / 镜像互信 JWT（HS256，spec 2.3.1 / 2.8）。
//
// 镜像签发的客户端令牌由站点 Worker 用同一 `VOICE_TRUST_SECRET` 校验：
//   - 头：{ alg: 'HS256', typ: 'JWT' }
//   - 声明：iss='zfvoice', sub=userId, role, name, ep=tokenEpoch, iat, exp, jti
//   - 校验：HS256 签名、iss、exp；`ep` 与站点 voice_users.token_epoch 比对（站点侧负责）。
//
// 本模块只做纯密码学封装，不读取数据库；密钥始终来自 Worker env，不落日志。

import { ApiError } from '../http/errors.js';
import { base64UrlEncode } from './tokens.js';

export const INTEROP_ISSUER = 'zfvoice';
export const INTEROP_TOKEN_TTL_SECONDS = 30 * 24 * 3600; // 30 天

function encoder() {
  return new TextEncoder();
}

/** 读取互信签名密钥；缺失或过短抛 `service_unavailable`（503）。 */
export function readTrustSecret(env) {
  const secret = typeof env?.VOICE_TRUST_SECRET === 'string' ? env.VOICE_TRUST_SECRET.trim() : '';
  if (secret.length < 16) {
    throw new ApiError('service_unavailable', 'Trust secret is not configured');
  }
  return secret;
}

/**
 * 签发互信令牌。
 *
 * @param {object} options
 * @param {string} options.subject account id
 * @param {string} [options.role] user/admin/guest
 * @param {string} [options.name] display name
 * @param {number} [options.epoch] token_epoch，默认 0
 * @param {number} [options.ttlSeconds] 默认 30 天
 * @param {Date} [options.now]
 * @param {string} [options.secret] 显式传入（测试用）；未传则读 env 由调用方负责
 * @returns {Promise<{token: string, expiresAt: string, ttlSeconds: number}>}
 */
export async function signInteropToken(options = {}) {
  const {
    subject,
    role = 'user',
    name,
    epoch = 0,
    ttlSeconds = INTEROP_TOKEN_TTL_SECONDS,
    now = new Date(),
    secret,
  } = options ?? {};

  if (typeof subject !== 'string' || subject.length < 1 || subject.length > 128) {
    throw new TypeError('subject must be a non-empty string');
  }
  if (!Number.isInteger(ttlSeconds) || ttlSeconds < 1 || ttlSeconds > 30 * 24 * 3600) {
    throw new TypeError('ttlSeconds must be between 1 and 30d');
  }
  const keySecret = secret;
  if (typeof keySecret !== 'string' || keySecret.length < 16) {
    throw new ApiError('service_unavailable', 'Trust secret is not configured');
  }

  const issuedAt = Math.floor(now.getTime() / 1000);
  const exp = issuedAt + ttlSeconds;

  const header = { alg: 'HS256', typ: 'JWT' };
  const payload = {
    iss: INTEROP_ISSUER,
    sub: subject,
    role,
    ep: Number(epoch) || 0,
    iat: issuedAt,
    exp,
    jti: crypto.randomUUID(),
  };
  if (typeof name === 'string' && name.length > 0) payload.name = name.slice(0, 128);

  const enc = encoder();
  const signingInput = `${base64UrlEncode(enc.encode(JSON.stringify(header)))}.${base64UrlEncode(enc.encode(JSON.stringify(payload)))}`;
  const key = await crypto.subtle.importKey(
    'raw',
    enc.encode(keySecret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign('HMAC', key, enc.encode(signingInput));
  const token = `${signingInput}.${base64UrlEncode(new Uint8Array(signature))}`;
  return {
    token,
    ttlSeconds,
    expiresAt: new Date(exp * 1000).toISOString(),
  };
}

function base64UrlDecode(text) {
  const padded = text.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (text.length % 4)) % 4);
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

/**
 * 校验互信令牌，返回解码后的声明；失败抛 `unauthorized`（401）。
 *
 * @param {string} token
 * @param {string} secret
 * @param {object} [options]
 * @param {Date} [options.now]
 */
export async function verifyInteropToken(token, secret, { now = new Date() } = {}) {
  if (typeof token !== 'string' || token.length < 20 || token.length > 8192) {
    throw new ApiError('unauthorized', 'Malformed token');
  }
  const parts = token.split('.');
  if (parts.length !== 3) throw new ApiError('unauthorized', 'Malformed token');

  const enc = encoder();
  const signingInput = `${parts[0]}.${parts[1]}`;
  const key = await crypto.subtle.importKey(
    'raw',
    enc.encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['verify'],
  );
  const signatureBytes = base64UrlDecode(parts[2]);
  const valid = await crypto.subtle.verify('HMAC', key, signatureBytes, enc.encode(signingInput));
  if (!valid) throw new ApiError('unauthorized', 'Invalid token signature');

  let payload;
  try {
    payload = JSON.parse(new TextDecoder().decode(base64UrlDecode(parts[1])));
  } catch {
    throw new ApiError('unauthorized', 'Malformed token');
  }

  if (payload?.iss !== INTEROP_ISSUER) throw new ApiError('unauthorized', 'Invalid token issuer');
  const exp = Number(payload.exp);
  if (!Number.isFinite(exp) || exp <= Math.floor(now.getTime() / 1000)) {
    throw new ApiError('unauthorized', 'Token expired');
  }
  if (typeof payload.sub !== 'string' || payload.sub.length === 0) {
    throw new ApiError('unauthorized', 'Malformed token subject');
  }
  return payload;
}
