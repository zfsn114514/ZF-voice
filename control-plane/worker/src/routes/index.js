// Route registration entry point.
//
// Each domain module under src/routes/ exports `registerXxxRoutes(router, deps)`.
// Domain modules must:
//   - validate inputs with src/http/validate.js helpers;
//   - enforce authentication/authorization server-side (never trust client roles
//     or server IDs);
//   - emit contract error codes via ApiError;
//   - map snake_case DB rows to camelCase JSON explicitly.
//
// Domain registrars are added here as they are implemented (B-03).

export function registerRoutes(router, deps) {
  void router;
  void deps;
}
