// Cloudflare Worker entry point. One app instance is created per isolate so
// the in-memory rate limiter is shared across requests handled by that isolate.

import { createApp } from './app.js';

let app;

export default {
  async fetch(request, env) {
    if (!app) app = createApp({});
    return app.fetch(request, env);
  },
};
