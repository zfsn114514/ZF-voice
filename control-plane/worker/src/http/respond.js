// Response construction helpers for the v1 JSON control plane.

export const JSON_CONTENT_TYPE = 'application/json; charset=utf-8';
export const PROTOCOL_VERSION = '1';

/**
 * Returns a Response with JSON body and standard ZFVoice headers.
 * `requestId` is echoed in X-Request-Id for correlation.
 */
export function jsonResponse(body, { status = 200, headers = {}, requestId } = {}) {
  const h = new Headers(headers);
  if (!h.has('Content-Type')) h.set('Content-Type', JSON_CONTENT_TYPE);
  if (!h.has('Cache-Control')) h.set('Cache-Control', 'no-store');
  h.set('X-Protocol-Version', PROTOCOL_VERSION);
  if (requestId) h.set('X-Request-Id', requestId);
  return new Response(JSON.stringify(body), { status, headers: h });
}

/** Returns a bodyless Response (e.g. 204 No Content). */
export function emptyResponse(status = 204, { headers = {}, requestId } = {}) {
  const h = new Headers(headers);
  h.delete('Content-Type');
  h.delete('Content-Length');
  if (!h.has('Cache-Control')) h.set('Cache-Control', 'no-store');
  h.set('X-Protocol-Version', PROTOCOL_VERSION);
  if (requestId) h.set('X-Request-Id', requestId);
  return new Response(null, { status, headers: h });
}
