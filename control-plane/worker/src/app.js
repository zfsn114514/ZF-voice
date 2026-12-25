// Application wiring: request context, version negotiation, routing, error
// envelope and rate-limit/protocol headers. Domain logic lives in routes/*.js.

import { Router } from './router.js';
import { ApiError, errorBody } from './http/errors.js';
import { jsonResponse, emptyResponse, PROTOCOL_VERSION } from './http/respond.js';
import { uuidv7 } from './auth/tokens.js';
import { createMemoryRateLimiter, rateLimitHeaders, clientKey } from './middleware/ratelimit.js';
import { registerRoutes } from './routes/index.js';

const UUID7_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

function resolveRequestId(request) {
  const incoming = request.headers.get('X-Request-Id');
  if (incoming && UUID7_RE.test(incoming)) return incoming;
  return uuidv7();
}

/**
 * Creates a ZFVoice control-plane application.
 *
 * @param {object} deps dependency injection for tests / adapters
 * @param {object} [deps.db] D1-compatible database binding
 * @param {() => Date|number|string} [deps.now] clock
 * @param {object} [deps.rateLimiter] limiter with `check(key, {limit, windowSeconds, nowMs})`
 * @param {(router: Router, deps: object) => void} [deps.registerRoutes] route registrar (defaults to the full route table)
 * @param {Array<(router: Router, deps: object) => void>} [deps.extraRoutes] additional registrars for tests
 */
export function createApp(deps = {}) {
  const router = new Router();
  const register = deps.registerRoutes ?? registerRoutes;
  register(router, deps);
  for (const extra of deps.extraRoutes ?? []) extra(router, deps);

  const rateLimiter = deps.rateLimiter ?? createMemoryRateLimiter();
  const clock = deps.now ?? (() => new Date());

  async function fetch(request, env = {}) {
    const requestId = resolveRequestId(request);
    const url = new URL(request.url);
    const now = () => {
      const value = clock();
      return value instanceof Date ? value : new Date(value);
    };
    let rateHeaders = {};

    const ctx = {
      request,
      env,
      url,
      method: request.method.toUpperCase(),
      params: {},
      requestId,
      db: deps.db ?? env?.DB ?? null,
      now,
      clientKey: () => clientKey(request),
      json: (body, init = {}) => jsonResponse(body, { ...init, requestId }),
      empty: (status = 204, headers = {}) => emptyResponse(status, { headers, requestId }),
      /**
       * Applies a fixed-window limit for `bucket`. Throws `rate_limited` (429)
       * when exceeded; limit headers are attached to the response either way.
       */
      rateLimit(bucket, { limit = 120, windowSeconds = 60, key } = {}) {
        const bucketKey = `${bucket}:${key ?? clientKey(request)}`;
        const result = rateLimiter.check(bucketKey, { limit, windowSeconds, nowMs: now().getTime() });
        rateHeaders = rateLimitHeaders(result);
        if (!result.allowed) {
          throw new ApiError('rate_limited', 'Rate limit exceeded', {
            details: { retryAfterSeconds: result.retryAfterSeconds },
          });
        }
        return result;
      },
    };

    const finalize = (response, extraHeaders = {}) => {
      const headers = new Headers(response.headers);
      headers.set('X-Request-Id', requestId);
      headers.set('X-Protocol-Version', PROTOCOL_VERSION);
      if (!headers.has('Cache-Control')) headers.set('Cache-Control', 'no-store');
      for (const [name, value] of Object.entries(rateHeaders)) headers.set(name, value);
      for (const [name, value] of Object.entries(extraHeaders)) headers.set(name, value);
      return new Response(response.body, {
        status: response.status,
        statusText: response.statusText,
        headers,
      });
    };

    try {
      const requestedVersion = request.headers.get('X-Protocol-Version');
      if (
        requestedVersion !== null &&
        requestedVersion.trim() !== '' &&
        requestedVersion.trim() !== PROTOCOL_VERSION
      ) {
        throw new ApiError('unsupported_version', `Only protocol version ${PROTOCOL_VERSION} is supported`);
      }

      const matched = router.match(ctx.method, url.pathname);
      if (!matched) {
        throw new ApiError('not_found', 'Resource not found');
      }
      ctx.params = matched.params;
      const response = await matched.route.handler(ctx);
      if (!(response instanceof Response)) {
        throw new TypeError('route handler did not return a Response');
      }
      return finalize(response);
    } catch (error) {
      let allowHeader;
      if (error instanceof ApiError && Array.isArray(error.allowedMethods)) {
        allowHeader = error.allowedMethods.join(', ');
      }
      if (!(error instanceof ApiError)) {
        // Redacted log line: never log request bodies, credentials or raw error text.
        console.error(
          JSON.stringify({
            level: 'error',
            event: 'unhandled_route_error',
            requestId,
            name: error?.name ?? 'Error',
            code: error?.code ?? null,
          }),
        );
      }
      const { status, body } = errorBody(error, requestId);
      const errorResponse = jsonResponse(body, {
        status,
        headers: allowHeader ? { Allow: allowHeader } : {},
        requestId,
      });
      return finalize(errorResponse);
    }
  }

  return { fetch, router };
}
