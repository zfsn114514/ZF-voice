// Fixed-window rate limiting. The default limiter stores counters in isolate
// memory, which is cheap and dependency-free but NOT globally consistent across
// Worker isolates/edge locations. A Cloudflare Rate Limiting binding or Durable
// Object can be injected later through `deps.rateLimiter` without changing
// route code (contract §1.10 headers are produced by `rateLimitHeaders`).

export function createMemoryRateLimiter({ maxBuckets = 10_000, nowMs } = {}) {
  const buckets = new Map();

  function evict(now) {
    for (const [key, bucket] of buckets) {
      if (bucket.resetAtMs <= now) buckets.delete(key);
    }
    // Hard cap against adversarial key cardinality: drop oldest insertions
    // until there is room for the new bucket.
    while (buckets.size >= maxBuckets) {
      const oldest = buckets.keys().next().value;
      if (oldest === undefined) break;
      buckets.delete(oldest);
    }
  }

  return {
    check(key, { limit, windowSeconds, nowMs: currentMs }) {
      const now = currentMs ?? nowMs ?? Date.now();
      const windowMs = windowSeconds * 1000;
      const windowStartMs = Math.floor(now / windowMs) * windowMs;
      const resetAtMs = windowStartMs + windowMs;
      let bucket = buckets.get(key);
      if (!bucket || bucket.resetAtMs <= now) {
        if (buckets.size >= maxBuckets) evict(now);
        bucket = { count: 0, resetAtMs };
        buckets.set(key, bucket);
      }
      bucket.count += 1;
      const remaining = Math.max(0, limit - bucket.count);
      const allowed = bucket.count <= limit;
      const retryAfterSeconds = allowed ? 0 : Math.max(1, Math.ceil((resetAtMs - now) / 1000));
      return {
        allowed,
        limit,
        remaining,
        resetAtMs,
        resetUnixSeconds: Math.floor(resetAtMs / 1000),
        retryAfterSeconds,
      };
    },
    reset() {
      buckets.clear();
    },
    get size() {
      return buckets.size;
    },
  };
}

export function rateLimitHeaders(result) {
  const headers = {
    'X-RateLimit-Limit': String(result.limit),
    'X-RateLimit-Remaining': String(result.remaining),
    'X-RateLimit-Reset': String(result.resetUnixSeconds),
  };
  if (!result.allowed) headers['Retry-After'] = String(result.retryAfterSeconds);
  return headers;
}

/** Client address hint for unauthenticated rate limit buckets (best effort). */
export function clientKey(request) {
  const cf = request.headers.get('CF-Connecting-IP');
  if (cf && cf.length <= 64) return cf;
  const forwarded = request.headers.get('X-Forwarded-For');
  if (forwarded) {
    const first = forwarded.split(',')[0]?.trim();
    if (first && first.length <= 64) return first;
  }
  return 'unknown';
}
