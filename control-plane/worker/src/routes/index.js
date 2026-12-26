// Route registration entry point for the v1 control plane worker.
//
// Each domain module under src/routes/ exports `registerXxxRoutes(router, deps)`.
// Modules validate inputs with src/http/validate.js helpers, enforce
// authentication/authorization server-side (never trusting client roles or
// server IDs), emit contract error codes via ApiError, and map snake_case DB
// rows to camelCase JSON explicitly.
//
// `/v1/host/*` endpoints are served by each host's Go data-plane service, not
// by this Worker (contract §2.6); they are intentionally not registered here.

import { registerAccountRoutes } from './accounts.js';
import { registerProfileRoutes } from './profiles.js';
import { registerServerRoutes } from './servers.js';
import { registerChannelRoutes } from './channels.js';
import { registerLiveKitRoutes } from './livekit.js';
import { registerMessageRoutes } from './messages.js';
import { registerUploadRoutes } from './uploads.js';
import { registerLivestreamRoutes } from './livestreams.js';
import { registerOAuthRoutes } from './oauth.js';
import { registerSyncRoutes } from './sync.js';

export function registerRoutes(router, deps) {
  registerAccountRoutes(router, deps);
  registerProfileRoutes(router, deps);
  registerOAuthRoutes(router, deps);
  registerServerRoutes(router, deps);
  registerChannelRoutes(router, deps);
  registerLiveKitRoutes(router, deps);
  registerMessageRoutes(router, deps);
  registerUploadRoutes(router, deps);
  registerLivestreamRoutes(router, deps);
  registerSyncRoutes(router, deps);
}
