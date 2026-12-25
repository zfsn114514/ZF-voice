# ZFVoice 控制平面 Worker（B-03）

Cloudflare Workers 控制平面实现。零运行时依赖，仅使用 Web 标准 API（`fetch`、`Request`/`Response`、Web Crypto），可直接部署到 Workers；测试在 Node 22 上通过内置 `node:test` 与 `node:sqlite` 运行。

**当前状态：** 共享基础层已完成并有自动化测试；业务域路由按域逐步实现（见 `src/routes/`）。未使用真实 `wrangler` 部署或连接 Cloudflare D1，`wrangler.toml` 是部署模板（占位 `database_id`）。

**Host Token 生命周期：** 注册签发时 `hostTokenExpiresAt` 为 1 小时后；每次成功心跳会在同一 `db.batch` 中把当前活跃令牌的 `expires_at` 顺延至 `now + 1h`（滑动续期，不重新签发或返回原始令牌）。主机持续心跳即可长期在线；若离线超过 TTL 令牌真实过期，需服主通过 `POST /v1/servers/{serverId}/rotate-host-token` 重新签发并更新主机凭据。

## 目录结构

```
src/
  index.js              Worker 入口（默认导出 fetch）
  app.js                createApp(deps)：路由匹配、版本协商、错误信封、限流头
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
    uploads.js          上传授权/附件元数据（2 端点；不含 `/v1/host/*`）
    livestreams.js      直播目录/申请/审批/心跳/结束/viewer-token/举报（9 端点）
test/
  helpers/memory-d1.js  真实执行 control-plane/migrations/*.sql 的内存 D1 适配器
  helpers/requests.js   makeRequest、readJson、createClock、seedAccount、seedSession
  infra.test.js         基础设施测试
  auth.test.js          认证/角色/令牌/审计测试
  oauth.test.js         OAuth 23 项测试（无真实网络）
```

## 运行测试

```bash
cd control-plane/worker
node --test
# 或
npm test
```

需要 Node >= 22.5（`node:sqlite`）。`node:test` 自动发现 `test/**/*.test.js`。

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
| `UPLOAD_TOKEN_SECRET` | 上传授权 HMAC-SHA256 签名（与 Go 主机数据面共享）；缺失时 `upload-authorization` 返回 503 |
| `OAUTH_GOOGLE_CLIENT_ID` / `OAUTH_GOOGLE_CLIENT_SECRET` | Google OAuth |
| `OAUTH_GITHUB_CLIENT_ID` / `OAUTH_GITHUB_CLIENT_SECRET` | GitHub OAuth |
| `OAUTH_STEAM_API_KEY` | Steam Web API |
| `OAUTH_ALLOWED_REDIRECT_URIS` | 可选，逗号分隔的精确重定向 URI 白名单；空则仅校验 `https://` |
| `PROTOCOL_VERSION` / `CORS_ALLOWED_ORIGINS` | 协议版本与浏览器 CORS 来源（见 `wrangler.toml`） |

密钥通过 `wrangler secret put <NAME>` 配置，不得写入仓库或日志。

## 未验证 / 未实现

- 未在真实 Cloudflare Workers / D1 环境部署或运行。
- 限流默认为每 isolate 内存实现（非全局精确）；可注入自定义 `rateLimiter` 或后续接入 Rate Limiting binding。
- CORS 未启用（`wrangler.toml` 预留 `CORS_ALLOWED_ORIGINS`）；原生 Flutter 客户端不需要，Web 互通前需按部署域名配置。
- 业务域路由见 `src/routes/` 与 `docs/AGENT_TASKS.md` B-03/B-04/C-01/C-02/C-03/E-01/F-02 状态。
- OAuth：未在真实 Google/GitHub/Steam 网络环境验证；Steam 回调 `code` 长度限制下无法携带完整 OpenID 断言（走 `check_authentication` + Web API 资料，生产前需决策完整验签）；Google ID token 仅校验 nonce/aud 声明，资料经 TLS userinfo 获取；旧 `voice_users`/`voice_identities`/`voice_sessions` 一次性兼容迁移脚本仍未实现（B-04 剩余）。
- 访客受限凭据（`authenticated-or-guest` 端点）在冻结契约与 schema 中无定义，相关端点当前要求有效 Session。
