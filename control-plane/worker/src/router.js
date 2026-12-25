// Minimal method + path router for the v1 control plane.
// Patterns use `:name` segments, e.g. "/v1/servers/:serverId/channels".
// Routes are matched in registration order; register static segments before
// parameterised siblings when both could match.

import { ApiError } from './http/errors.js';

function splitPath(pathname) {
  return pathname.split('/').filter((part) => part !== '');
}

function matchSegments(patternSegments, pathSegments) {
  if (patternSegments.length !== pathSegments.length) return null;
  const params = {};
  for (let i = 0; i < patternSegments.length; i += 1) {
    const pattern = patternSegments[i];
    const actual = pathSegments[i];
    if (pattern.startsWith(':')) {
      const name = pattern.slice(1);
      if (!actual) return null;
      try {
        params[name] = decodeURIComponent(actual);
      } catch {
        return null;
      }
    } else if (pattern !== actual) {
      return null;
    }
  }
  return params;
}

export class Router {
  constructor() {
    this.routes = [];
  }

  add(method, pattern, handler, options = {}) {
    if (typeof handler !== 'function') throw new TypeError('route handler must be a function');
    if (!pattern.startsWith('/')) throw new TypeError('route pattern must start with /');
    const normalizedMethod = method.toUpperCase();
    this.routes.push({
      method: normalizedMethod,
      pattern,
      segments: splitPath(pattern),
      handler,
      options,
    });
    return this;
  }

  get(pattern, handler, options) {
    return this.add('GET', pattern, handler, options);
  }

  post(pattern, handler, options) {
    return this.add('POST', pattern, handler, options);
  }

  put(pattern, handler, options) {
    return this.add('PUT', pattern, handler, options);
  }

  patch(pattern, handler, options) {
    return this.add('PATCH', pattern, handler, options);
  }

  delete(pattern, handler, options) {
    return this.add('DELETE', pattern, handler, options);
  }

  /**
   * Resolves a request to `{ route, params }`, or throws
   * `405 method_not_allowed` when the path exists under another method.
   * Returns null when no route matches the path at all.
   */
  match(method, pathname) {
    const normalizedMethod = method.toUpperCase();
    const pathSegments = splitPath(pathname);
    const allowed = [];
    for (const route of this.routes) {
      const params = matchSegments(route.segments, pathSegments);
      if (params === null) continue;
      if (route.method === normalizedMethod) {
        return { route, params };
      }
      allowed.push(route.method);
    }
    if (allowed.length > 0) {
      const unique = [...new Set(allowed)].sort();
      const error = new ApiError('method_not_allowed', `Method ${normalizedMethod} is not allowed for this resource`);
      error.details = { allowed };
      error.allowedMethods = unique;
      throw error;
    }
    return null;
  }
}
