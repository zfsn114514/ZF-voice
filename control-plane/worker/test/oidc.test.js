// Unit tests for local Google ID token verification (src/auth/oidc.js).
// All keys, JWKS documents and tokens are generated offline; the fetch
// implementation is injected, so no test touches the network.

import test from 'node:test';
import assert from 'node:assert/strict';

import { GOOGLE_JWKS_URL, IdTokenError, createGoogleIdTokenVerifier } from '../src/auth/oidc.js';
import { createRsaKeyPair, googleClaims, jwksResponse, signJwt } from './helpers/oidc-fixtures.js';

const CLIENT_ID = 'google-client-id';
const NONCE = 'nonce-value-0123456789';
const NOW_MS = Date.UTC(2026, 11, 25, 8, 0, 0);

function makeVerifier({ keyPairs, fetchImpl, nowMs = () => NOW_MS, jwksUrl = GOOGLE_JWKS_URL } = {}) {
  const calls = [];
  const doFetch = async (url, init = {}) => {
    calls.push({ url: String(url), method: init.method, headers: init.headers ?? {} });
    if (fetchImpl) return fetchImpl(url, init, calls.length);
    return jwksResponse(keyPairs);
  };
  const verifier = createGoogleIdTokenVerifier({ fetchImpl: doFetch, jwksUrl, nowMs });
  return { verifier, calls };
}

function validToken(keyPair, overrides = {}) {
  return signJwt({
    header: { alg: 'RS256', typ: 'JWT', kid: keyPair.kid, ...(overrides.header ?? {}) },
    payload: googleClaims({ clientId: CLIENT_ID, nonce: NONCE, nowMs: NOW_MS, ...(overrides.claims ?? {}) }),
    keyPair,
  });
}

async function assertRejected(promise, kind = 'invalid_grant') {
  await assert.rejects(promise, (error) => {
    assert.ok(error instanceof IdTokenError, `expected IdTokenError, got ${error?.name}`);
    assert.equal(error.kind, kind);
    // Redaction: no token material in the message.
    assert.ok(!/eyJ/.test(error.message), 'error message must not contain token material');
    return true;
  });
}

test('a correctly signed RS256 ID token verifies and returns its claims', async () => {
  const keyPair = createRsaKeyPair();
  const { verifier, calls } = makeVerifier({ keyPairs: [keyPair] });
  const claims = await verifier.verifyIdToken({
    idToken: validToken(keyPair),
    clientId: CLIENT_ID,
    nonce: NONCE,
  });
  assert.equal(claims.sub, 'google-uid-1');
  assert.equal(claims.aud, CLIENT_ID);
  assert.equal(claims.nonce, NONCE);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, GOOGLE_JWKS_URL);
  assert.equal(calls[0].method, 'GET');
  assert.equal(calls[0].headers.Accept, 'application/json');
});

test('the JWKS is cached: a second verification does not refetch', async () => {
  const keyPair = createRsaKeyPair();
  const { verifier, calls } = makeVerifier({ keyPairs: [keyPair] });
  const token = validToken(keyPair);
  await verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE });
  await verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE });
  assert.equal(calls.length, 1, 'cached JWKS must not be refetched');
});

test('an unknown kid triggers exactly one refresh and then succeeds', async () => {
  const first = createRsaKeyPair({ kid: 'kid-old' });
  const rotated = createRsaKeyPair({ kid: 'kid-new' });
  const { verifier, calls } = makeVerifier({
    fetchImpl: (url, init, callNumber) => jwksResponse(callNumber === 1 ? [first] : [first, rotated]),
  });
  const token = validToken(rotated);
  const claims = await verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE });
  assert.equal(claims.sub, 'google-uid-1');
  assert.equal(calls.length, 2, 'exactly one forced refresh');
});

test('an unknown kid that stays unknown after the refresh is rejected', async () => {
  const known = createRsaKeyPair({ kid: 'kid-known' });
  const stranger = createRsaKeyPair({ kid: 'kid-stranger' });
  const { verifier, calls } = makeVerifier({ keyPairs: [known] });
  await assertRejected(verifier.verifyIdToken({ idToken: validToken(stranger), clientId: CLIENT_ID, nonce: NONCE }));
  assert.equal(calls.length, 2, 'one initial fetch plus one forced refresh, no retry loop');
});

test('tampered payloads, tampered signatures and foreign keys are rejected', async () => {
  const keyPair = createRsaKeyPair();
  const attacker = createRsaKeyPair({ kid: keyPair.kid });

  // Payload swapped after signing.
  const good = validToken(keyPair);
  const [header, , signature] = good.split('.');
  const forgedPayload = Buffer.from(
    JSON.stringify(googleClaims({ clientId: CLIENT_ID, nonce: NONCE, nowMs: NOW_MS, sub: 'victim-sub' })),
  ).toString('base64url');
  const { verifier } = makeVerifier({ keyPairs: [keyPair] });
  await assertRejected(
    verifier.verifyIdToken({ idToken: `${header}.${forgedPayload}.${signature}`, clientId: CLIENT_ID, nonce: NONCE }),
  );

  // Signature bytes altered.
  const flipped = `${good.slice(0, -2)}${good.slice(-2) === 'AA' ? 'BB' : 'AA'}`;
  await assertRejected(verifier.verifyIdToken({ idToken: flipped, clientId: CLIENT_ID, nonce: NONCE }));

  // Signed by a different key that claims the trusted kid.
  const foreign = signJwt({
    header: { alg: 'RS256', typ: 'JWT', kid: keyPair.kid },
    payload: googleClaims({ clientId: CLIENT_ID, nonce: NONCE, nowMs: NOW_MS }),
    keyPair: attacker,
  });
  await assertRejected(verifier.verifyIdToken({ idToken: foreign, clientId: CLIENT_ID, nonce: NONCE }));
});

test('algorithm confusion, missing signatures and missing kids are rejected', async () => {
  const keyPair = createRsaKeyPair();
  const { verifier } = makeVerifier({ keyPairs: [keyPair] });
  const claims = googleClaims({ clientId: CLIENT_ID, nonce: NONCE, nowMs: NOW_MS });

  const none = signJwt({ header: { alg: 'none', typ: 'JWT', kid: keyPair.kid }, payload: claims, unsigned: true });
  await assertRejected(verifier.verifyIdToken({ idToken: none, clientId: CLIENT_ID, nonce: NONCE }));

  const hs256 = signJwt({
    header: { alg: 'HS256', typ: 'JWT', kid: keyPair.kid },
    payload: claims,
    signature: Buffer.from('not-a-real-hmac-signature').toString('base64url'),
  });
  await assertRejected(verifier.verifyIdToken({ idToken: hs256, clientId: CLIENT_ID, nonce: NONCE }));

  const noKid = signJwt({ header: { alg: 'RS256', typ: 'JWT' }, payload: claims, keyPair });
  await assertRejected(verifier.verifyIdToken({ idToken: noKid, clientId: CLIENT_ID, nonce: NONCE }));

  const emptySig = signJwt({ header: { alg: 'RS256', typ: 'JWT', kid: keyPair.kid }, payload: claims, unsigned: true });
  await assertRejected(verifier.verifyIdToken({ idToken: emptySig, clientId: CLIENT_ID, nonce: NONCE }));

  const twoSegments = validToken(keyPair).split('.').slice(0, 2).join('.');
  await assertRejected(verifier.verifyIdToken({ idToken: twoSegments, clientId: CLIENT_ID, nonce: NONCE }));
});

test('issuer, audience, azp, expiry, iat and nonce claims are enforced', async () => {
  const keyPair = createRsaKeyPair();
  const { verifier } = makeVerifier({ keyPairs: [keyPair] });
  const token = (claims) =>
    signJwt({
      header: { alg: 'RS256', typ: 'JWT', kid: keyPair.kid },
      payload: googleClaims({ clientId: CLIENT_ID, nonce: NONCE, nowMs: NOW_MS, overrides: claims }),
      keyPair,
    });

  await assertRejected(verifier.verifyIdToken({ idToken: token({ iss: 'https://evil.example.test' }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ aud: 'other-client-id' }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ azp: 'other-client-id' }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ exp: Math.floor(NOW_MS / 1000) - 3600 }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ iat: Math.floor(NOW_MS / 1000) + 3600 }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ exp: 'soon' }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ nonce: 'other-nonce' }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ nonce: undefined }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ sub: '' }), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token({ nbf: Math.floor(NOW_MS / 1000) + 3600 }), clientId: CLIENT_ID, nonce: NONCE }));

  // A missing expected nonce is a hard failure: the token cannot be bound to a flow.
  await assertRejected(verifier.verifyIdToken({ idToken: token({}), clientId: CLIENT_ID, nonce: '' }));

  // Accepted variants: array audience, accounts.google.com issuer, small leeway.
  const arrayAud = await verifier.verifyIdToken({ idToken: token({ aud: ['other', CLIENT_ID] }), clientId: CLIENT_ID, nonce: NONCE });
  assert.equal(arrayAud.aud[1], CLIENT_ID);
  const shortIssuer = await verifier.verifyIdToken({ idToken: token({ iss: 'accounts.google.com' }), clientId: CLIENT_ID, nonce: NONCE });
  assert.equal(shortIssuer.iss, 'accounts.google.com');
  const leeway = await verifier.verifyIdToken({
    idToken: token({ exp: Math.floor(NOW_MS / 1000) - 30 }),
    clientId: CLIENT_ID,
    nonce: NONCE,
  });
  assert.ok(leeway.exp < Math.floor(NOW_MS / 1000));
});

test('JWKS failures fail closed with redacted, typed errors', async () => {
  const keyPair = createRsaKeyPair();
  const token = validToken(keyPair);

  const non200 = makeVerifier({ fetchImpl: () => jwksResponse([keyPair], { status: 503 }) });
  await assertRejected(non200.verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE }), 'upstream');

  const badJson = makeVerifier({
    fetchImpl: () => new Response('<html>not json</html>', { status: 200, headers: { 'Content-Type': 'application/json' } }),
  });
  await assertRejected(badJson.verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE }), 'invalid_response');

  const emptyKeys = makeVerifier({ fetchImpl: () => jwksResponse([], { body: { keys: [] } }) });
  await assertRejected(emptyKeys.verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE }), 'invalid_response');

  const nonRsa = makeVerifier({
    fetchImpl: () => jwksResponse([], { body: { keys: [{ kty: 'EC', kid: keyPair.kid, crv: 'P-256', x: 'a', y: 'b' }] } }),
  });
  await assertRejected(nonRsa.verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE }), 'invalid_response');

  const network = makeVerifier({
    fetchImpl: () => {
      throw new Error('ECONNREFUSED 10.0.0.1');
    },
  });
  await assertRejected(network.verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE }), 'unavailable');

  const timeout = makeVerifier({
    fetchImpl: () => {
      const error = new Error('aborted');
      error.name = 'AbortError';
      throw error;
    },
  });
  await assertRejected(timeout.verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE }), 'timeout');

  const redirect = makeVerifier({
    fetchImpl: () => new Response('', { status: 302, headers: { Location: 'https://evil.example.test/certs' } }),
  });
  await assertRejected(redirect.verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE }), 'invalid_response');
});

test('an expired JWKS cache is refetched and an oversized token is rejected', async () => {
  const keyPair = createRsaKeyPair();
  let now = NOW_MS;
  const { verifier, calls } = makeVerifier({ keyPairs: [keyPair], nowMs: () => now });
  const token = validToken(keyPair);
  await verifier.verifyIdToken({ idToken: token, clientId: CLIENT_ID, nonce: NONCE });
  assert.equal(calls.length, 1);
  // max-age=3600 -> cache expires after an hour.
  now += 3600 * 1000 + 1000;
  const refreshed = signJwt({
    header: { alg: 'RS256', typ: 'JWT', kid: keyPair.kid },
    payload: googleClaims({ clientId: CLIENT_ID, nonce: NONCE, nowMs: now }),
    keyPair,
  });
  await verifier.verifyIdToken({ idToken: refreshed, clientId: CLIENT_ID, nonce: NONCE });
  assert.equal(calls.length, 2, 'expired cache must be refetched');

  await assertRejected(verifier.verifyIdToken({ idToken: 'a'.repeat(9000), clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: '', clientId: CLIENT_ID, nonce: NONCE }));
  await assertRejected(verifier.verifyIdToken({ idToken: token, clientId: '', nonce: NONCE }), 'invalid_response');
});
