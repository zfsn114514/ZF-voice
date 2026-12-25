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
  db/d1.js              D1 查询辅助（first/all/run）、固定 3 位小数秒时间、游标编解码
  audit.js              append-only audit_logs 写入（actor 快照 + 脱敏 details）
  middleware/
    idempotency.js      runIdempotent：D1 idempotency_keys 表重放/冲突
    ratelimit.js        单 isolate 固定窗口限流 + X-RateLimit-* / Retry-After
  routes/
    index.js            路由注册入口（registerRoutes）
test/
  helpers/memory-d1.js  真实执行 control-plane/migrations/*.sql 的内存 D1 适配器
  helpers/requests.js   makeRequest、readJson、createClock、seedAccount、seedSession
  infra.test.js         基础设施测试
  auth.test.js          认证/角色/令牌/审计测试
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

## 未验证 / 未实现

- 未在真实 Cloudflare Workers / D1 环境部署或运行。
- 限流默认为每 isolate 内存实现（非全局精确）；可注入自定义 `rateLimiter` 或后续接入 Rate Limiting binding。
- CORS 未启用（`wrangler.toml` 预留 `CORS_ALLOWED_ORIGINS`）；原生 Flutter 客户端不需要，Web 互通前需按部署域名配置。
- 业务域路由见 `src/routes/` 与 `docs/AGENT_TASKS.md` B-03/B-04/C-01/C-02/C-03/E-01/F-02 状态。
