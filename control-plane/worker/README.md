# ZFVoice 控制平面 Worker（B-03）

Cloudflare Workers 控制平面实现。零运行时依赖，仅使用 Web 标准 API（`fetch`、`Request`/`Response`、Web Crypto），可直接部署到 Workers；测试在 Node 22 上通过内置 `node:test` 与 `node:sqlite` 运行。

**当前状态：** 共享基础层已完成并有自动化测试；业务域路由按域逐步实现（见 `src/routes/`）。未使用真实 `wrangler` 部署或连接 Cloudflare D1，`wrangler.toml` 是部署模板（占位 `database_id`）。

**Host Token 生命周期：** 注册签发时 `hostTokenExpiresAt` 为 1 小时后；每次成功心跳会在同一 `db.batch` 中把当前活跃令牌的 `expires_at` 顺延至 `now + 1h`（滑动续期，不重新签发或返回原始令牌）。主机持续心跳即可长期在线；若离线超过 TTL 令牌真实过期，需服主通过 `POST /v1/servers/{serverId}/rotate-host-token` 重新签发并更新主机凭据。

## 目录结构

```
src/
  index.js              Worker 入口（默认导出 fetch 与 scheduled）
  app.js                createApp(deps)：路由匹配、版本协商、错误信封、限流头
  maintenance.js         定时维护：消息 90 天保留清理、过期会话/幂等/OAuth 状态清理、直播掉线置 offline
  router.js             method + 路径匹配（支持 :param），405 带 Allow
  http/
    errors.js           23 个契约错误码 + ApiError + 脱敏错误信封
    respond.js          jsonResponse / emptyResponse / 协议头
    validate.js         UUIDv7、RFC3339、分页、幂等键、流式限长 JSON 解析
  auth/
    tokens.js           uuidv7 / randomToken / sha256Hex / Bearer 解析
    sessions.js         Session、服务器角色、Host Token、Enrollment Token、签发辅助
    livekit.js          LiveKit HS256 短期 Token 签名
    oauth.js            OAuth PKCE S256 / state / nonce / 脱敏资料 / Google、GitHub、Steam 适配器
  db/d1.js              D1 查询辅助（first/all/run）、固定 3 位小数秒时间、游标编解码
  audit.js              append-only audit_logs 写入（actor 快照 + 脱敏 details）
  middleware/
    idempotency.js      runIdempotent：D1 idempotency_keys 表重放/冲突
    ratelimit.js        单 isolate 固定窗口限流 + X-RateLimit-* / Retry-After
  routes/
    index.js            路由注册入口（registerRoutes）
    accounts.js         账户/会话/密码/资料（12 端点）
    profiles.js         资料同步
    oauth.js            OAuth 登录/关联/解绑（5 端点）
    servers.js          服务器注册/发现/心跳/成员/角色/封禁/禁言（15 端点）
    channels.js         频道/加入/成员/白名单（9 端点）
    livekit.js          频道 LiveKit Token（1 端点）
    messages.js         聊天消息（3 端点）
    uploads.js          上传授权/附件元数据（2 端点；附件元数据签发主机可验签的 download_token 与 X-Attachment-Delete-Token；不含 `/v1/host/*`）
    livestreams.js      直播目录/申请/审批/心跳/结束/viewer-token/举报（9 端点）
test/
  helpers/memory-d1.js  真实执行 control-plane/migrations/*.sql 的内存 D1 适配器
  helpers/requests.js   makeRequest、readJson、createClock、seedAccount、seedSession
  infra.test.js         基础设施测试
  auth.test.js          认证/角色/令牌/审计测试
  oauth.test.js         OAuth 23 项测试（无真实网络）
  legacy-migration.test.js  旧账户迁移脚本与旧哈希登录升级（17 项）
  maintenance.test.js   定时维护 sweep、批量上限、scheduled 入口与脱敏日志
```

## 定时维护（Cron）

`wrangler.toml` 配置 `[triggers] crons = ["*/10 * * * *"]`，Worker `scheduled` 入口调用 `runScheduledMaintenance(env)`；每次运行受 `MAINTENANCE_BATCH_LIMIT`（500）与 `MAINTENANCE_MAX_BATCHES`（20）限制，剩余记录由下次 cron 继续清理，不修改 `audit_logs` 与账户：

- `messages`：删除 `expires_at <= now` 的消息（90 天保留期，不是永久历史）；关联 `attachment_metadata.message_id` 按外键置 NULL；
- `sessions`：删除已过期会话（已撤销但未过期者保留至自然过期）；
- `idempotency_keys`、`oauth_idempotency_keys`、`oauth_authorization_states`、`oauth_link_requests`：删除已过期记录；
- `live_streams`：`state='live'` 且心跳租约 `expires_at <= now` 的直播推进为 `offline`（三次 15 秒心跳缺失）。

未在真实 Cloudflare Cron/Workers 环境验证执行频率与时区行为；`scheduled` 使用当前时间，测试通过 `now` 注入验证。

## 运行测试

```bash
cd control-plane/worker
node --test
# 或
npm test
```

需要 Node >= 22.5（`node:sqlite`）。`node:test` 自动发现 `test/**/*.test.js`。当前全量 184 项通过。

## 编写业务域路由的约定

1. 每个域一个文件 `src/routes/<domain>.js`，导出 `register<Domain>Routes(router, deps)`。集成时在 `src/routes/index.js` 注册。
2. 所有输入用 `src/http/validate.js` 校验；失败抛出 `ApiError`（优先 `validation_error`，字段路径写在 `details.field`）。
3. 鉴权：`resolveSession` / `requireSession`（用户 Bearer）、`requireServerMember(ctx, serverId, { roles })`（服务器级角色）、`requireHostToken`（主机令牌）、`requireEnrollmentToken`（一次性注册令牌）。**不得信任客户端传来的角色或资源所属 `serverId`**。
4. 创建资源/签发凭证的 `POST` 使用 `runIdempotent`（账号主体）或域内幂等列（访客/主机主体）；`Idempotency-Key` 为 UUIDv7。
5. 列表端点使用 `parsePagination` + 稳定排序（通常 `created_at DESC, id DESC`）+ `encodeCursor`/`decodeCursor` 绑定 scope 与主体，返回 `{ items, nextCursor, hasMore }`。
6. 写库使用 snake_case 列；响应 JSON 使用 camelCase 字段，显式映射，不直接返回 `SELECT *` 行对象。
7. 敏感操作写 `writeAuditLog`（actors/details 必须脱敏）。
8. 对未认证/公开端点调用 `ctx.rateLimit(...)`；所有响应自动带 `X-Request-Id`、`X-Protocol-Version` 与限流头。
9. 错误消息与日志不得包含 token、密码、密钥或原始数据库错误。
10. 时间写库用 `nowIso(ctx.now())`（固定 3 位小数秒 UTC）。

## 环境变量与密钥

| 名称 | 用途 |
|---|---|
| `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` | LiveKit HS256 短期 Token 签名；缺失时相关端点返回 503 |
| `UPLOAD_TOKEN_SECRET` | 上传授权与附件下载/删除令牌共用的 HMAC-SHA256 签名密钥（与 Go 主机数据面共享）；缺失时 `upload-authorization` 与 `GET /v1/attachments/{attachmentId}` 均返回 503（fail closed） |
| `OAUTH_GOOGLE_CLIENT_ID` / `OAUTH_GOOGLE_CLIENT_SECRET` | Google OAuth |
| `OAUTH_GITHUB_CLIENT_ID` / `OAUTH_GITHUB_CLIENT_SECRET` | GitHub OAuth |
| `OAUTH_STEAM_API_KEY` | Steam Web API |
| `OAUTH_STEAM_RETURN_TO` / `OAUTH_STEAM_REALM` / `OAUTH_STEAM_OP_ENDPOINT` | 可选，Steam OpenID 断言校验的期望 `openid.return_to` / `openid.realm` / `openid.op_endpoint`；缺省分别取 `redirectUri?state=<state>`、`redirectUri` 的 origin、`https://steamcommunity.com/openid/login` |
| `OAUTH_GOOGLE_JWKS_URL` | 仅测试用：覆盖 Google JWKS 地址（默认 `https://www.googleapis.com/oauth2/v3/certs`）；生产不要设置 |
| `OAUTH_ALLOWED_REDIRECT_URIS` | 可选，逗号分隔的精确重定向 URI 白名单；空则仅校验 `https://` |
| `PROTOCOL_VERSION` / `CORS_ALLOWED_ORIGINS` | 协议版本与浏览器 CORS 来源（见 `wrangler.toml`） |

密钥通过 `wrangler secret put <NAME>` 配置，不得写入仓库或日志。

### 附件下载令牌

`GET /v1/attachments/{attachmentId}` 在每次读取元数据时重新校验调用者会话、服务器成员与频道访问（含私有频道），通过后在 `downloadUrl` 追加 `download_token` 查询参数：`base64url(JSON) + "." + base64url(HMAC-SHA256(UPLOAD_TOKEN_SECRET, payloadPart))`，`typ = zfvoice-download-v1`，字段 `attachmentId/serverId/channelId/uploaderId/userId/iat/exp/jti`，TTL 300 秒；`uploaderId` 是附件上传者，`userId` 是本次请求者。Go 主机数据面用同一密钥本地验签（无需回调 Worker），绑定附件与主机服务器，仅授权一次 GET 下载，不授权 DELETE。成员/封禁/可见性变更在下一次元数据请求时生效（已签发令牌最多再存活 300 秒）；撤销依赖短 TTL 与重新签发，密钥轮换会使所有未过期令牌同时失效。令牌位于 URL 查询参数，模组/部署侧应避免在访问日志或第三方 Referer 中记录完整 `downloadUrl`。

同一响应在调用者就是附件上传者、或服务器 `owner`/`admin` 时，还会在响应头 `X-Attachment-Delete-Token` 返回结构相同、`typ = zfvoice-delete-v1` 的删除令牌（独立 `jti`，TTL 300 秒，绑定同一 `attachmentId/serverId/channelId/uploaderId/userId`）；普通成员只得到下载令牌。删除令牌不会写入 `downloadUrl`，避免可分享的下载链接携带删除权限；主机只接受 `Authorization: Bearer <delete token>` 用于 `DELETE /v1/host/attachments/{attachmentId}`，且仅授权删除该令牌绑定的附件，不授权下载。

## 未验证 / 未实现

- 未在真实 Cloudflare Workers / D1 环境部署或运行。
- 限流默认为每 isolate 内存实现（非全局精确）；可注入自定义 `rateLimiter` 或后续接入 Rate Limiting binding。
- CORS 未启用（`wrangler.toml` 预留 `CORS_ALLOWED_ORIGINS`）；原生 Flutter 客户端不需要，Web 互通前需按部署域名配置。
- 业务域路由见 `src/routes/` 与 `docs/AGENT_TASKS.md` B-03/B-04/C-01/C-02/C-03/E-01/F-02 状态。
- OAuth：未在真实 Google/GitHub/Steam 网络环境验证。Google `id_token` 已用 WebCrypto 做本地 RS256 验签（`src/auth/oidc.js`：JWKS 缓存 + 未知 `kid` 单次刷新、严格 `alg=RS256`、nonce/aud/iss/exp/iat 校验），token 端点未返回 `id_token` 或验签失败一律拒绝且不建号；仅由离线 mock 测试覆盖。Steam 已改为 fail closed：只接受 Steam `check_authentication` 返回 `is_valid:true` 的完整 OpenID 断言（并校验 `claimed_id`/`identity` 一致、`return_to`/`realm`/`op_endpoint` 匹配、安全字段在 `openid.signed` 内），仅格式合法的 `claimed_id` 一律拒绝；但冻结契约 `OAuthCallbackRequest.code` ≤512 字符无法承载完整断言，路由会以 `validation_error` 拒绝，**Steam 登录当前不可用**，需契约放宽或服务端中转断言。旧 `voice_*` 账户迁移脚本（`control-plane/tools/legacy-account-migration.mjs`）与登录时旧哈希透明升级已实现并有本地测试，但未在真实 D1 或生产旧库演练。
- 访客受限凭据（`authenticated-or-guest` 端点）在冻结契约与 schema 中无定义，相关端点当前要求有效 Session。
