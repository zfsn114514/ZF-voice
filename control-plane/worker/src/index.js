// Cloudflare Worker entry point. One app instance is created per isolate so
// the in-memory rate limiter is shared across requests handled by that isolate.
// The `scheduled` handler drives bounded retention/expiry maintenance (E-01
// message retention, F-02 livestream offline transition, expired ephemeral
// records); see src/maintenance.js.

import { createApp } from './app.js';
import { runScheduledMaintenance } from './maintenance.js';

let app;

export default {
  async fetch(request, env) {
    if (!app) app = createApp({});
    return app.fetch(request, env);
  },

  async scheduled(_event, env, _ctx) {
    await runScheduledMaintenance(env);
  },
};
