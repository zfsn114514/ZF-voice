// Canonical ZFVoice v1 error definitions (docs/contracts/error-codes.json).
// Keep this table in sync with the contract; test/infra.test.js asserts it.

export const ERROR_STATUS = Object.freeze({
  bad_request: 400,
  validation_error: 400,
  unsupported_version: 426,
  unauthorized: 401,
  forbidden: 403,
  not_found: 404,
  method_not_allowed: 405,
  conflict: 409,
  idempotency_conflict: 409,
  precondition_failed: 412,
  payload_too_large: 413,
  quota_exceeded: 413,
  unsupported_media_type: 415,
  range_not_satisfiable: 416,
  expired: 401,
  replay_rejected: 409,
  request_timeout: 408,
  rate_limited: 429,
  unknown_action: 400,
  handler_error: 500,
  internal_error: 500,
  service_unavailable: 503,
  gateway_timeout: 504,
});

export const MAX_ERROR_MESSAGE_LENGTH = 512;

/**
 * An error that maps directly to the v1 error envelope:
 *   { "error": { "code", "message", "requestId", "details"? } }
 *
 * `message` and `details` must already be safe to show to clients: never pass
 * tokens, secrets, file contents or raw upstream error text.
 */
export class ApiError extends Error {
  constructor(code, message, options = {}) {
    const status = options.status ?? ERROR_STATUS[code];
    if (!status) {
      throw new TypeError(`Unknown ZFVoice error code: ${code}`);
    }
    super(sanitizeMessage(message, code));
    this.name = 'ApiError';
    this.code = code;
    this.status = status;
    this.details = options.details;
  }

  static validation(field, reason, message = 'Request validation failed') {
    return new ApiError('validation_error', message, { details: { field, reason } });
  }

  static badRequest(reason, field) {
    return new ApiError('bad_request', reason, field ? { details: { field } } : undefined);
  }

  static unauthorized(message = 'Authentication required') {
    return new ApiError('unauthorized', message);
  }

  static forbidden(message = 'You do not have permission to perform this action') {
    return new ApiError('forbidden', message);
  }

  static notFound(message = 'Resource not found') {
    return new ApiError('not_found', message);
  }
}

export function sanitizeMessage(message, fallback) {
  const text = typeof message === 'string' && message.trim() !== '' ? message.trim() : fallback;
  // Strip CR/LF and cap length so error payloads cannot be used for log or UI injection.
  const singleLine = text.replace(/[\r\n]+/g, ' ');
  return singleLine.length > MAX_ERROR_MESSAGE_LENGTH
    ? `${singleLine.slice(0, MAX_ERROR_MESSAGE_LENGTH - 1)}…`
    : singleLine;
}

/**
 * Build a contract-shaped error body. Unknown errors are mapped to a fixed,
 * redacted `internal_error` envelope; internal error text never reaches clients.
 */
export function errorBody(err, requestId) {
  if (err instanceof ApiError) {
    const error = { code: err.code, message: err.message, requestId };
    if (err.details !== undefined) error.details = err.details;
    return { status: err.status, body: { error } };
  }
  return {
    status: 500,
    body: { error: { code: 'internal_error', message: 'Internal server error', requestId } },
  };
}
