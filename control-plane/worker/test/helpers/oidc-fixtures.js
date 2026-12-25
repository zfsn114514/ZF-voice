// Offline OIDC fixtures: RSA key pairs, JWKS documents and signed ID tokens.
// Everything is generated locally with node:crypto; no test touches the network.

import { generateKeyPairSync, createSign } from 'node:crypto';

const BASE64URL = (buf) => Buffer.from(buf).toString('base64url');

/** Creates an RSA key pair plus its public JWK (with `kid`). */
export function createRsaKeyPair({ kid = 'test-kid-1' } = {}) {
  const { publicKey, privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const jwk = publicKey.export({ format: 'jwk' });
  return {
    kid,
    privateKey,
    publicJwk: { kty: 'RSA', kid, use: 'sig', alg: 'RS256', n: jwk.n, e: jwk.e },
  };
}

/** Builds a JWKS response body from one or more key pairs. */
export function jwksBody(...keyPairs) {
  return { keys: keyPairs.map((pair) => ({ ...pair.publicJwk })) };
}

/** JWKS JSON response with an explicit Cache-Control header. */
export function jwksResponse(keyPairs, { maxAge = 3600, status = 200, body } = {}) {
  const payload = body ?? jwksBody(...keyPairs);
  return new Response(JSON.stringify(payload), {
    status,
    headers: { 'Content-Type': 'application/json', 'Cache-Control': `public, max-age=${maxAge}` },
  });
}

/**
 * Signs a compact JWT.
 *
 * @param {object} params
 * @param {object} params.header JOSE header (alg/kid/typ)
 * @param {object} params.payload claims
 * @param {object} [params.keyPair] RSA key pair used for the signature
 * @param {string} [params.signature] explicit signature segment (for tampering tests)
 * @param {boolean} [params.unsigned] omit the signature segment entirely
 */
export function signJwt({ header, payload, keyPair, signature, unsigned = false }) {
  const headerSegment = BASE64URL(JSON.stringify(header));
  const payloadSegment = BASE64URL(JSON.stringify(payload));
  if (unsigned) return `${headerSegment}.${payloadSegment}.`;
  if (typeof signature === 'string') return `${headerSegment}.${payloadSegment}.${signature}`;
  const signer = createSign('RSA-SHA256');
  signer.update(`${headerSegment}.${payloadSegment}`);
  signer.end();
  const sig = signer.sign(keyPair.privateKey);
  return `${headerSegment}.${payloadSegment}.${BASE64URL(sig)}`;
}

/** Default Google-shaped claims, relative to `nowMs`. */
export function googleClaims({ clientId, nonce, sub = 'google-uid-1', nowMs = Date.now(), overrides = {} } = {}) {
  const nowSeconds = Math.floor(nowMs / 1000);
  return {
    iss: 'https://accounts.google.com',
    aud: clientId,
    sub,
    nonce,
    iat: nowSeconds - 5,
    exp: nowSeconds + 3600,
    name: 'G User',
    picture: 'https://cdn.example.com/g.png',
    ...overrides,
  };
}

/** Encodes an arbitrary segment the way a JWT does (used for malformed inputs). */
export function encodeSegment(value) {
  return BASE64URL(typeof value === 'string' ? value : JSON.stringify(value));
}
