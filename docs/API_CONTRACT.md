# ZFVoice 跨平台 API 契约（v1 冻结版）

- **契约版本：** `1.0.0`（协议版本 `X-Protocol-Version: 1`）
- **适用平台：** Flutter Windows / Flutter Android / Web 客户端 / Go Host / Cloudflare Worker（控制平面）
- **基线提交：** `87de145`（A-01、A-02 已完成）
- **权威文件：** 本文与 `docs/contracts/` 下的机器可读契约共同定义 v1 契约；一致性由 `node --test docs/contracts` 校验。
- **实现状态声明（重要）：** 本文冻结的是**协议契约**，不代表服务端已实现。截至 `87de145`，**只有** Go Host 回环只读 `GET /healthz`、`GET /readyz` 以及受保护本机 IPC 的 `ping`、`host.info`、`host.status`、`livekit.status` 属于**已实现并有自动化测试**；本文第 2 节所有控制平面与主机文件服务端点均为 **契约已冻结 / 实现未实现**（由 B-02/B-03/C/E/F 等任务实现）。详见第 4 节状态矩阵。

---

## 1. 传输与通用约定

### 1.1 传输与端点平面

| 平面 | 传输 | 地址与边界 | 承载内容 |
|---|---|---|---|
| 控制平面（Cloudflare Worker + D1） | HTTPS（`TLS 1.2+`） | 部署提供的 HTTPS 基址 + `/v1` 前缀 | 身份、OAuth、服务器目录、频道目录、权限、短期 LiveKit Token、直播目录元数据、资料同步、附件元数据与上传授权 |
| LiveKit 媒体（服主自托管 SFU） | WSS 信令 + UDP 优先 / ICE-STUN / 可用时 TCP 回退 | 控制平面返回的 `livekitUrl`；客户端直连 | 实时语音、视频、屏幕共享；**当前版本不使用 TURN** |
| 文件数据面（服主自托管主机 Go 服务） | HTTPS 直连 | `uploadUrl` 指向服主主机 `/v1/host/*`；不经 Worker / KV / Tunnel | 5 GB 附件分块上传、续传、Range 下载 |
| Go Host 本机 HTTP | 仅回环 HTTP（`127.0.0.1:17890`） | 仅 `GET /healthz`、`GET /readyz` | 只读健康检查，无管理动作、无 Bearer 解析（ADR-0001） |
| Go Host 本机管理 | 受保护 Windows Named Pipe IPC（`\\.\pipe\ZFVoiceHost.Mgmt.v1`） | 4 字节大端长度前缀 + UTF-8 JSON，单帧 ≤ 65536 字节 | `host.status`、`livekit.status` 等管理动作（ADR-0001/0002） |

禁止事项：不得由 Cloudflare Worker、KV 或 Cloudflare Tunnel 中转实时媒体或 5 GB 附件正文；不得在 Worker 内存中缓存数 GB 文件；不得新增 TURN；所有权限必须由服务端校验，客户端角色标记与隐藏按钮不构成授权。

### 1.2 版本前缀与版本协商

- 所有控制平面与主机文件数据面路径以 `/v1` 开头；Go Host 回环健康路径 `/healthz`、`/readyz` 为 ADR-0001 已冻结例外，不带版本前缀。
- 客户端可在请求中携带 `X-Protocol-Version: 1`（可选）；服务端在响应中返回 `X-Protocol-Version: 1`，并在版本协商失败时返回 `X-Protocol-Version-Min`、`X-Protocol-Version-Max`。
- 请求版本超出支持范围返回 HTTP `426` 与错误码 `unsupported_version`；IPC 版本不符返回 `unsupported_version` 并关闭连接。
- 本机 IPC 协议版本 `ProtocolVersion = MinProtocolVersion = MaxProtocolVersion = 1`；`host.status` 的 `schema_version = 1`。

### 1.3 JSON 字段命名与数据库映射

- **HTTP/文件数据面 JSON 字段统一 `camelCase`**（如 `userId`、`serverId`、`createdAt`、`expiresAt`、`nextCursor`）。
- **与 B-02 并行约定：** D1 / SQLite 表列统一 `snake_case`（如 `user_id`、`server_id`、`created_at`），由 B-02 数据访问层显式映射到 camelCase JSON；不得让数据库列名直接泄漏到 API 响应。
- **既有冻结例外（不得重命名）：** ADR-0001/0002 已实现的 IPC 帧与 `StatusSnapshot`、`LiveKitStatus`、`host.info`、`/healthz`、`/readyz` 响应沿用 Go `json` tag 的 `snake_case`（逐字段见第 3.3 节）；错误对象中的 `requestId` 是 `request_id` 关联字段的 camelCase JSON 表示，同时回显到 `X-Request-Id` 响应头。
- 客户端必须忽略未知字段；服务端不得在 v1 中移除或改变既有字段语义。

### 1.4 时间格式

- 所有时间字段为 **RFC3339 UTC**，以 `Z` 结尾，不接受非 UTC 偏移（如 `+08:00`）；小数秒可选（Go `time.RFC3339Nano` 输出的 9 位小数合法）。
- 正则：`^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$`（机器可读定义见 `docs/contracts/schemas/common.json#/$defs/rfc3339Utc`）。
- Unix 秒仅用于 `X-RateLimit-Reset`（速率限制窗口重置时间），不用于资源时间字段。

### 1.5 ID 规则：统一 UUIDv7

- **选择：** 所有新生成的资源 ID（用户、会话、OAuth 关联、服务器、频道、成员、审核记录、消息、附件、上传会话、直播、直播申请、举报、幂等键、请求关联 ID）统一为 **RFC 9562 UUIDv7** 小写连字符字符串，并满足 `^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`。
- **理由：**
  1. 时间有序：B-02 的 D1/SQLite 使用 `TEXT` 主键与 B-Tree 索引，UUIDv7 的字典序近似时间序，可避免 UUIDv4 随机插入导致的索引页分裂与写放大。
  2. 天然支持按创建时间排序的游标分页与消息顺序，无需暴露自增序号（避免枚举用户量/消息量）。
  3. 跨 Cloudflare Worker、Go Host、Flutter/Dart、Web/JS 均可本地无协调生成；Dart/JS/Go 无需解析自定义编码。
  4. 122 位随机性降低跨服务并发碰撞概率，48 位毫秒时间戳便于排障与过期判断。
- **例外：** Bearer session/host/enrollment/upload token 与 LiveKit JWT 是不透明字符串（不要求是 UUIDv7）；OAuth `providerSubject` 是第三方原始标识；分页 `cursor` 是不透明 base64url 串（客户端不得解析）。
- 外部输入的 ID 必须校验 UUIDv7 格式；禁止接受客户端自报的 `serverId`/`role` 来提升权限。

### 1.6 错误格式与 HTTP 状态码映射

所有控制平面与主机文件数据面错误使用统一信封（IPC 错误为扁平 `{code,message}`，见第 3.5 节）：

```json
{
  "error": {
    "code": "forbidden",
    "message": "server-scoped permission denied",
    "details": { "requiredRole": "owner" },
    "requestId": "019a0000-0000-7000-8000-000000000001"
  }
}
```

- `code`（必填）：下表中的规范错误码；`message`（必填）：≤512 字符且已脱敏的可读说明；`details`（可选）：结构化脱敏细节，绝不包含密钥、密码、Token、文件正文或凭据 URL；`requestId`（必填）：UUIDv7，与 `X-Request-Id` 响应头一致。
- 每个响应均带 `X-Request-Id`、`X-Protocol-Version`、`X-RateLimit-Limit`、`X-RateLimit-Remaining`、`X-RateLimit-Reset`；`429` 额外带 `Retry-After`。

| 错误码 | HTTP 状态码 | IPC | 语义 |
|---|---|---|---|
| `bad_request` | 400 | 是 | 请求/帧/头格式错误 |
| `validation_error` | 400 | 否 | Schema 或业务校验失败 |
| `unsupported_version` | 426 | 是 | 协议版本不在支持范围内 |
| `unauthorized` | 401 | 是 | 缺少、无效或已撤销的凭据 |
| `forbidden` | 403 | 是 | 已认证但缺少服务器/频道级权限 |
| `not_found` | 404 | 否 | 资源不存在或对调用者不可见 |
| `method_not_allowed` | 405 | 否 | 路径不支持该方法（仅 Go Host 回环 HTTP 使用） |
| `conflict` | 409 | 否 | 状态冲突（重复 OAuth 身份、一账户最多一服务器等） |
| `idempotency_conflict` | 409 | 否 | 幂等键被不同载荷或不同主体复用 |
| `precondition_failed` | 412 | 否 | `If-Match` / `expectedVersion` 不匹配 |
| `payload_too_large` | 413 | 否 | 请求体/分块超过上限 |
| `quota_exceeded` | 413 | 否 | 服务器存储或用户配额耗尽 |
| `unsupported_media_type` | 415 | 否 | `Content-Type` 或附件 MIME 不被允许 |
| `range_not_satisfiable` | 416 | 否 | 请求的字节范围不可满足 |
| `expired` | 401 | 是 | 会话、Token 或上传授权已过期 |
| `replay_rejected` | 409 | 是 | IPC 请求 ID 或序列号重复（防重放） |
| `request_timeout` | 408 | 是 | 服务端动作执行超时 |
| `rate_limited` | 429 | 是 | 触发速率限制，见 `Retry-After` |
| `unknown_action` | 400 | 是 | 未知 IPC 动作名 |
| `handler_error` | 500 | 是 | IPC handler 失败，消息固定脱敏 |
| `internal_error` | 500 | 否 | 未预期服务端错误，消息脱敏 |
| `service_unavailable` | 503 | 否 | 依赖服务暂时不可用 |
| `gateway_timeout` | 504 | 否 | 上游或服主主机响应超时 |

规范错误码清单与映射的唯一机器可读源为 `docs/contracts/error-codes.json`，由 `contract.test.mjs` 与 `schemas/error.json`、Go `server/internal/ipc/errors.go` 交叉校验。

### 1.7 分页

- 所有列表端点使用 **cursor + limit**，禁止 offset 分页（避免大表偏移与并发漂移）。
- 请求参数：`cursor`（不透明 base64url，取自上一次 `nextCursor`，首次省略）、`limit`（整数 `1..100`，默认 `20`，硬上限 `100`）。
- 响应：`{ "items": [...], "nextCursor": "<string|null>", "hasMore": false }`（`nextCursor` 为 `null` 表示末页）。服务端须将游标绑定到请求主体与查询范围，非法/过期/跨作用域游标返回 `bad_request`。
- 游标不透明；客户端不得解码或依赖其内部结构。

### 1.8 幂等键

- 所有创建资源或签发短期凭证的 `POST` 端点必须携带 `Idempotency-Key`（UUIDv7 字符串）；服务端保留 24 小时（`86400` 秒）。
- 相同键 + 相同请求体哈希 + 相同主体 → 返回首次结果并附加 `Idempotency-Replayed: true`；相同键 + 不同载荷或主体 → `409 idempotency_conflict`。
- 心跳、登出、直播结束等重复执行天然幂等的操作标记为 `not-required`；分块上传 `PUT` 使用 `X-Chunk-Sha256` 与块索引实现确定性幂等，不使用 `Idempotency-Key`。

### 1.9 鉴权头与鉴权级别

- 控制平面与文件数据面使用 `Authorization: Bearer <token>`；D1 仅保存 Session Token 的 SHA-256 哈希，不保存明文。
- 鉴权级别（OpenAPI `x-permission` 与 `security` 对应）：
  - `public`：无需凭据（服务器发现、公开直播目录等）；
  - `authenticated`：有效用户 Session Token；
  - `authenticated-or-guest`：访客可加入公开频道、聊天与只读公开直播，但不能管理；访客身份仍由服务端签发受限凭据；
  - `owner` / `owner-or-admin` / `server-member` / `author-or-admin`：服务器级权限，全部由服务端根据 D1 中的服务器成员角色校验，**禁止跨服务器权限提升**；
  - `enrollment`：一次性主机注册令牌；`host`：绑定 `serverId` 的主机令牌；`upload-token`：短期单用途上传授权；`loopback-read-only`：仅本机回环 HTTP 健康检查。
- 权限语义：`owner > admin > member > guest`；平台运维权限与服务器服主/管理员角色分离；封禁、禁言、角色降级必须在媒体 Token 与文件访问路径即时生效并支持撤销。

### 1.10 速率限制与 `Retry-After`

- 所有控制平面与主机文件数据面响应包含 `X-RateLimit-Limit`、`X-RateLimit-Remaining`、`X-RateLimit-Reset`（Unix 秒）；触发限制返回 `429 rate_limited` 与 `Retry-After`（整数秒）。
- 分块上传与下载按服务器、频道、用户维度独立限流；服务器级上传/下载带宽限制由服主配置并在 Go 文件服务执行。

### 1.11 版本协商与兼容性策略

- **向后兼容（同版本内新增）：** 允许新增可选请求字段、新增响应字段、新增枚举值（客户端必须忽略未知字段与未知枚举值）；不得改变既有字段类型、语义或必填性。
- **破坏性变更：** 字段删除/重命名、类型变更、必填性收紧、错误码语义变更、端点移除 → 必须递增路径版本（`/v2`）并给出并行支持窗口与迁移说明；不得在 `/v1` 上静默变更。
- **宿主状态：** ADR-0001/0002 已冻结 IPC 协议版本 1 与 `schema_version: 1`；若五维状态结构发生破坏性变更，须新增 ADR 并递增 `schema_version`，旧字段名不得就地重命名。
- **客户端兼容：** 客户端依据 `X-Protocol-Version` / `minVersion` / `maxVersion` 判断兼容性，版本不兼容时给出明确提示，不得静默降级到旧媒体链路。

### 1.12 脱敏要求

- 日志、错误消息、`details`、测试快照与 UI 不得包含：密码、Session/Host/Enrollment/Upload Token、OAuth Secret、LiveKit API Key/Secret、DPAPI 密文、签名私钥、生产凭据或个人隐私数据。
- `public_reachability.target` 仅允许 `https://host:port` 形式，禁止回显凭据与 query；`last_error` / `reason` 截断至 ≤512 字符并去除换行。
- 服务端 handler 非预期错误统一映射为 `internal_error` / `handler_error` 固定脱敏消息；`status` 与 `/healthz` 快照完全不含字段级密钥。

### 1.13 实时媒体与文件数据面边界

- `iceServers` 在 v1 中**仅允许 STUN**（`stun:` / `stuns:`），schema 正则禁止 `turn:`；当前版本不使用 TURN，客户端在对称型 NAT / CGNAT 下必须如实报告连接失败。
- 客户端从控制平面取得服务器地址与短期 LiveKit JWT 后直连服主 SFU；JWT 绑定 `(serverId, channelId, userId, sessionId)` 与能力集合，默认 TTL 600 秒、上限 900 秒。
- 附件字节由客户端直连服主主机 HTTPS 上传/下载，控制平面只签发短期单用途授权与保存元数据，不代理文件正文。

---

## 2. 核心资源数据模型与端点清单

> 除特别注明「已实现」者外，本节所有端点均为 **契约=FROZEN / 实现=未实现**。机器可读定义见 `docs/contracts/openapi.yaml`、`docs/contracts/paths/*.yaml` 与 `docs/contracts/schemas/*.json`。

### 2.1 账户与会话

**模型：**
- `User`：`userId`(UUIDv7)、`username`、`displayName`、`avatarUrl|null`、`accountStatus`(`active|suspended|deleted`)、`createdAt`、`updatedAt`。
- `Session`：`sessionId`、`userId`、`deviceLabel|null`、`createdAt`、`lastSeenAt`、`expiresAt`、`revokedAt|null`；明文 Token 仅在 `AuthResult.sessionToken` 返回一次。
- `AuthResult`：`user`、`session`、`sessionToken`。

| 方法 | 路径 | 鉴权级别 | 权限边界 | 主要错误码 | 状态 |
|---|---|---|---|---|---|
| POST | `/v1/auth/register` | public | 新账户；幂等键必填；邀请码原子消费 | `validation_error`, `conflict`, `idempotency_conflict`, `rate_limited` | 契约冻结/未实现 |
| POST | `/v1/auth/login` | public | 校验账户状态；幂等键必填 | `unauthorized`, `validation_error`, `rate_limited` | 契约冻结/未实现 |
| POST | `/v1/auth/logout` | authenticated | 仅撤销当前会话 | `unauthorized`, `expired` | 契约冻结/未实现 |
| GET | `/v1/auth/me` | authenticated | 仅当前用户 | `unauthorized`, `expired` | 契约冻结/未实现 |
| POST | `/v1/auth/sessions/refresh` | authenticated | 轮换当前 Token 并作废旧 Token | `unauthorized`, `expired` | 契约冻结/未实现 |
| GET | `/v1/auth/sessions` | authenticated | 仅当前用户；分页 | `unauthorized`, `expired` | 契约冻结/未实现 |
| DELETE | `/v1/auth/sessions/{sessionId}` | self-or-operator | 仅本人或平台运维 | `forbidden`, `not_found` | 契约冻结/未实现 |
| PATCH | `/v1/auth/password` | authenticated | 校验旧密码并撤销其他会话 | `validation_error`, `unauthorized` | 契约冻结/未实现 |
| DELETE | `/v1/account` | authenticated | 级联清理身份关联、会话与头像元数据 | `conflict`, `forbidden` | 契约冻结/未实现 |

### 2.2 OAuth 关联

- 支持 `google`（OIDC code + PKCE）、`github`（OAuth App code）、`steam`（OpenID 2.0 `check_authentication`）；身份组合键为 `(provider, providerSubject)`。
- 身份重叠时**不得静默创建重复账户**：回调返回 `conflict` 与一次性 `linkToken`，已登录用户再调用 `/v1/auth/oauth/link` 显式确认关联。
- `OAuthIdentity`：`provider`、`providerSubject`、`userId`、`linkedAt`；`OAuthStartResult`：`authorizationUrl`、`state`、`expiresAt`；`OAuthCallbackResult`：`user`、`session`、`sessionToken`、`requiresLinkConfirmation`、`linkToken|null`。

| 方法 | 路径 | 鉴权级别 | 权限边界 | 主要错误码 | 状态 |
|---|---|---|---|---|---|
| POST | `/v1/auth/oauth/{provider}/start` | public | PKCE `state` 绑定会话；幂等键必填 | `validation_error`, `rate_limited` | 契约冻结/未实现 |
| POST | `/v1/auth/oauth/{provider}/callback` | public | 校验 `state`、防回调重放；冲突需显式关联 | `conflict`, `unauthorized`, `request_timeout` | 契约冻结/未实现 |
| GET | `/v1/auth/oauth/identities` | authenticated | 仅当前用户；分页 | `unauthorized`, `forbidden` | 契约冻结/未实现 |
| POST | `/v1/auth/oauth/link` | authenticated | 校验 `linkToken` 与当前用户 | `conflict`, `expired`, `forbidden` | 契约冻结/未实现 |
| DELETE | `/v1/auth/oauth/{provider}` | authenticated | 至少保留一种可用登录方式 | `conflict`, `forbidden` | 契约冻结/未实现 |

### 2.3 服务器注册、发现与心跳

- `Server`：`serverId`、`ownerId`、`name`、`description`、`region`、`status`(`online|offline`)、`discoveryVisible`、`livekitUrl`(`wss://...`)、`iceServers`（仅 STUN）、`onlineUserCount`、`limits`(`maxConcurrentUsers`、`maxChannels`、`maxLivestreams`、`maxUploadBytesPerUser|null`、`maxDownloadBytesPerUser|null`)、`lastHeartbeatAt|null`、`createdAt`、`updatedAt`。公开响应**绝不包含** Host Token、DPAPI 密文或服主私有主机指标。
- 注册流程：车主 `POST /v1/servers` 获取一次性 `enrollmentToken` → Go Host 以 `EnrollmentBearer` 调用 `POST /v1/servers/register` 获取 `hostToken` → Go Host 周期调用 `POST /v1/servers/{serverId}/heartbeat`；控制平面在心跳过期后标记 `offline` 并允许恢复上线。一个账户最多创建一个服务器。
- `ServerHeartbeat`：`livekitHealthy`、`serverTime`，可选 `onlineUsers`、`activeRooms`；扩展性能指标（CPU/内存/吞吐）属后续扩展/待验证，不纳入 v1 必填字段。
- `MyServerEntry`（`GET /v1/servers/mine`）：`server`（与 `Server` 完全一致）、`role`（`owner|admin|member`）；响应信封 `{ "items": [MyServerEntry], "nextCursor": null, "hasMore": false }`，当前一账号最多一个服务器，预留不做分页。

| 方法 | 路径 | 鉴权级别 | 权限边界 | 主要错误码 | 状态 |
|---|---|---|---|---|---|
| GET | `/v1/servers` | public | 仅公开可发现服务器；分页 | `validation_error`, `rate_limited` | 契约冻结/未实现 |
| GET | `/v1/servers/mine` | authenticated | 调用者所属的全部服务器（owner/admin/member，active 成员）；忽略 `discovery_visible` 与心跳状态，owner 在前、其余按加入时间倒序；不做分页 | `unauthorized`, `expired`, `forbidden`, `not_found`, `rate_limited` | 契约冻结/未实现 |
| POST | `/v1/servers` | authenticated-owner | 一账户最多一服务器；幂等键必填 | `conflict`, `quota_exceeded` | 契约冻结/未实现 |
| POST | `/v1/servers/register` | enrollment | 一次性短期注册令牌绑定 `serverId` | `unauthorized`, `expired`, `conflict` | 契约冻结/未实现 |
| GET | `/v1/servers/{serverId}` | public-or-server-member | 公开元数据；有效 Session 且为该服务器 active 成员时，即使 `discovery_visible=0` 或心跳离线也返回完整 Server；未认证或非成员按 404 处理，不泄露服务器是否存在 | `unauthorized`, `expired`, `forbidden`, `not_found` | 契约冻结/未实现 |
| PATCH | `/v1/servers/{serverId}` | owner | 仅服主；限额校验 | `forbidden`, `not_found`, `conflict` | 契约冻结/未实现 |
| DELETE | `/v1/servers/{serverId}` | owner | 仅服主；频道与数据处置需明确确认流程 | `forbidden`, `conflict` | 契约冻结/未实现 |
| POST | `/v1/servers/{serverId}/heartbeat` | host | Host Token 必须匹配路径 `serverId` | `unauthorized`, `expired`, `forbidden` | 契约冻结/未实现 |
| POST | `/v1/servers/{serverId}/rotate-host-token` | owner | 仅服主；旧 Token 撤销 | `forbidden`, `expired` | 契约冻结/未实现 |

### 2.4 频道与成员/角色

- `Channel`：`channelId`、`serverId`、`name`、`topic`、`visibility`(`public|private`)、`passwordRequired`、`whitelistEnabled`、`maxMembers|null`、`createdBy`、`createdAt`、`updatedAt`。
- `Member`：`serverId`、`userId`、`role`(`owner|admin|member|guest`)、`nickname|null`、`joinedAt`、`mutedUntil|null`、`bannedUntil|null`。
- `ChannelJoinResult`：`channelId`、`serverId`、`roomName`、`joinedAt`、`canPublish`、`canSubscribe`。
- 频道密码仅由服务端校验（不返回密码哈希）；成员角色严格限定在所属服务器内；封禁/禁言为持久化服务器级审核状态并在媒体授权路径强制执行。

| 方法 | 路径 | 鉴权级别 | 权限边界 | 主要错误码 | 状态 |
|---|---|---|---|---|---|
| GET | `/v1/servers/{serverId}/channels` | public-or-authenticated | 按可见性过滤；分页 | `not_found`, `forbidden` | 契约冻结/未实现 |
| POST | `/v1/servers/{serverId}/channels` | owner-or-admin | 服务器级管理 + 频道数上限 | `forbidden`, `quota_exceeded`, `conflict` | 契约冻结/未实现 |
| GET | `/v1/channels/{channelId}` | public-or-authenticated | 私密频道需成员资格 | `not_found`, `forbidden` | 契约冻结/未实现 |
| PATCH | `/v1/channels/{channelId}` | owner-or-admin | 所属服务器范围 | `forbidden`, `not_found` | 契约冻结/未实现 |
| DELETE | `/v1/channels/{channelId}` | owner-or-admin | 所属服务器范围；在线成员拒绝删除需明确策略 | `forbidden`, `conflict` | 契约冻结/未实现 |
| POST | `/v1/channels/{channelId}/join` | authenticated-or-guest | 公开/私密、密码、白名单、禁言/封禁、容量原子校验 | `forbidden`, `conflict`, `quota_exceeded` | 契约冻结/未实现 |
| GET | `/v1/channels/{channelId}/members` | authenticated-or-guest | 按频道可见性；分页 | `forbidden`, `not_found` | 契约冻结/未实现 |
| GET | `/v1/channels/{channelId}/whitelist` | owner-or-admin | 仅所属服务器管理 | `forbidden` | 契约冻结/未实现 |
| PUT | `/v1/channels/{channelId}/whitelist` | owner-or-admin | 仅所属服务器管理 | `forbidden`, `validation_error` | 契约冻结/未实现 |
| GET | `/v1/servers/{serverId}/members` | server-member | 服务器成员列表；分页 | `forbidden`, `not_found` | 契约冻结/未实现 |
| PATCH | `/v1/servers/{serverId}/members/{userId}` | owner-or-admin | 仅服务器级角色；禁止跨服务器提升 | `forbidden`, `conflict` | 契约冻结/未实现 |
| DELETE | `/v1/servers/{serverId}/members/{userId}` | owner-or-admin | 踢出仅限所属服务器 | `forbidden`, `not_found` | 契约冻结/未实现 |
| POST | `/v1/servers/{serverId}/bans` | owner-or-admin | 持久化封禁；幂等键必填 | `forbidden`, `conflict` | 契约冻结/未实现 |
| DELETE | `/v1/servers/{serverId}/bans/{userId}` | owner-or-admin | 解封 | `forbidden`, `not_found` | 契约冻结/未实现 |
| POST | `/v1/servers/{serverId}/mutes` | owner-or-admin | 持久化禁言，在媒体授权层执行 | `forbidden`, `conflict` | 契约冻结/未实现 |
| DELETE | `/v1/servers/{serverId}/mutes/{userId}` | owner-or-admin | 解除禁言 | `forbidden`, `not_found` | 契约冻结/未实现 |

### 2.5 LiveKit 短期 Token 签发

- `LiveKitTokenResult`：`token`、`url`(`wss://`)、`roomName`、`serverId`、`channelId`、`userId`、`canPublish`、`canSubscribe`、`canPublishData`、`canUpdateOwnMetadata`、`expiresAt`、`issuedAt`、`iceServers`（仅 STUN）。
- 签发前必须重新执行统一频道授权路径：验证频道属于目标服务器、用户有权加入、未被封禁/禁言、频道容量未超；**不得信任客户端传入的 `serverId`、`role` 或发布元数据**。默认 TTL 600 秒、上限 900 秒；权限变化后 Token 与发布能力必须可撤销。

| 方法 | 路径 | 鉴权级别 | 权限边界 | 主要错误码 | 状态 |
|---|---|---|---|---|---|
| POST | `/v1/channels/{channelId}/livekit-token` | authenticated | 服务端派生能力集合；幂等键必填 | `forbidden`, `precondition_failed`, `conflict` | 契约冻结/未实现 |

### 2.6 聊天消息与 5 GB 附件上传会话

**硬限制：** 单附件最大 **5,000,000,000 字节**（十进制 5 GB，取代旧版 8 MiB）；文本消息 ≤500 字符；v1 每条消息最多附带 1 个附件（多条附件属后续扩展/待验证）。

**数据模型：**
- `ChatMessage`：`messageId`、`channelId`、`serverId`、`senderId`、`senderDisplayName`、`content`、`attachmentIds`（v1 上限 1）、`createdAt`、`editedAt|null`、`deletedAt|null`。旧版 100 条内存缓冲区不是永久历史；新持久化与保留策略由 E-01 实现并显式记录。
- `Attachment`：`attachmentId`、`serverId`、`channelId`、`uploaderId`、`filename`、`mimeType`、`sizeBytes`（≤5,000,000,000）、`sha256Hex`、`downloadUrl`、`createdAt`、`deletedAt|null`；**内部 `storageKey` 不向客户端暴露**。
- `UploadAuthorization`：`uploadToken`、`uploadUrl`（直指服主主机）、`serverId`、`channelId`、`userId`、`maxBytes: 5000000000`、`chunkSize: 8388608`、`expiresAt`。
- `UploadSession`：`uploadSessionId`、`serverId`、`channelId`、`uploaderId`、`status`(`active|completed|aborted|expired`)、`maxBytes: 5000000000`、`chunkSize`（1 MiB..16 MiB）、`totalBytes|null`、`uploadedBytes`、`receivedChunkIndexes`（0..596）、`createdAt`、`expiresAt`。
- `UploadChunkResult`：`chunkIndex`、`chunkSizeBytes`、`uploadedBytes`；`UploadCompleteResult`：`attachmentId`、`sizeBytes`、`sha256Hex`、`mimeType`、`filename`、`committedAt`。

**上传/续传/下载流程：**
1. 客户端向控制平面申请短期单用途上传授权（支付/配额/频道成员与可见性校验）。
2. 客户端凭 `UploadBearer` 直连服主主机 `POST /v1/host/uploads` 创建会话；服务器返回 `chunkSize` 与过期时间。
3. 客户端对缺失块执行 `PUT /v1/host/uploads/{uploadSessionId}/chunks/{chunkIndex}`，请求头 `X-Chunk-Sha256`，请求体为原始字节；服务端流式写入临时文件并逐块校验，不得整体载入内存；重复块与乱序块幂等处理。
4. 中断后 `GET /v1/host/uploads/{uploadSessionId}` 查询 `receivedChunkIndexes` 仅续传缺失块；过期临时文件后台清理。
5. `POST /v1/host/uploads/{uploadSessionId}/complete` 校验 `totalBytes ≤ 5,000,000,000` 与完整文件 SHA-256 后原子提交；附件元数据关联聊天消息。
6. 下载 `GET /v1/host/attachments/{attachmentId}` 每次重新校验服务器/频道/成员可见性，支持单个 HTTP `Range: bytes=start-end`（`206 Partial Content`、`Accept-Ranges: bytes`、`Content-Range`、`ETag`、`Content-Disposition`），非法范围返回 `416 range_not_satisfiable`。
7. 每一次上传、续传、完成与下载均重新检查频道成员关系与权限；遵循服务器存储配额与带宽限制；禁止 Worker/KV/Tunnel 代理正文。

| 方法 | 路径 | 鉴权级别 | 权限边界 | 主要错误码 | 状态 |
|---|---|---|---|---|---|
| GET | `/v1/channels/{channelId}/messages` | authenticated-or-guest | 频道可见性；cursor 分页 | `forbidden`, `not_found` | 契约冻结/未实现 |
| POST | `/v1/channels/{channelId}/messages` | authenticated-or-guest | 500 字符、≤1 附件；幂等键必填 | `payload_too_large`, `forbidden` | 契约冻结/未实现 |
| DELETE | `/v1/channels/{channelId}/messages/{messageId}` | author-or-admin | 作者或所属服务器 owner/admin | `forbidden`, `not_found` | 契约冻结/未实现 |
| POST | `/v1/channels/{channelId}/attachments/upload-authorization` | authenticated | 单用途短期授权；≤5,000,000,000 | `forbidden`, `quota_exceeded` | 契约冻结/未实现 |
| GET | `/v1/attachments/{attachmentId}` | authenticated | 控制平面元数据；逐次权限校验 | `forbidden`, `not_found` | 契约冻结/未实现 |
| POST | `/v1/host/uploads` | upload-token | 直连服主主机；幂等键必填 | `payload_too_large`, `quota_exceeded`, `expired` | 契约冻结/未实现 |
| GET | `/v1/host/uploads/{uploadSessionId}` | upload-token | 仅会话所属上传者 | `forbidden`, `expired`, `not_found` | 契约冻结/未实现 |
| PUT | `/v1/host/uploads/{uploadSessionId}/chunks/{chunkIndex}` | upload-token | `X-Chunk-Sha256` 校验；流式落盘 | `payload_too_large`, `conflict`, `request_timeout` | 契约冻结/未实现 |
| POST | `/v1/host/uploads/{uploadSessionId}/complete` | upload-token | 总大小与 SHA-256 校验后原子提交 | `precondition_failed`, `quota_exceeded`, `forbidden` | 契约冻结/未实现 |
| DELETE | `/v1/host/uploads/{uploadSessionId}` | upload-token | 中止并清理临时文件 | `forbidden`, `not_found` | 契约冻结/未实现 |
| GET | `/v1/host/attachments/{attachmentId}` | authenticated-or-download-token | 逐次权限校验；单 Range 下载 | `range_not_satisfiable`, `forbidden`, `expired` | 契约冻结/未实现 |
| DELETE | `/v1/host/attachments/{attachmentId}` | uploader-or-admin | 删除文件并释放配额 | `forbidden`, `not_found` | 契约冻结/未实现 |

### 2.7 跨服务器直播目录

- `Livestream`：`livestreamId`、`serverId`、`serverName`、`channelId`、`title`、`coverUrl|null`、`viewerCount`、`state`(`requested|approved|live|ended|rejected|offline`)、`startedAt|null`、`endedAt|null`、`createdAt`、`updatedAt`。
- `LivestreamRequest`：`requestId`、`serverId`、`channelId`、`applicantId`、`title`、`coverUrl|null`、`status`(`pending|approved|rejected`)、`reviewedBy|null`、`reviewedAt|null`、`reason|null`、`createdAt`。
- 流程：成员申请开播 → 服主审批 → 开播心跳与观看人数上报 → 掉线/结束 → 举报与下线；目录条目仅包含公开元数据，观看端需获取独立 viewer-only LiveKit Token 以支持多路观看。

| 方法 | 路径 | 鉴权级别 | 权限边界 | 主要错误码 | 状态 |
|---|---|---|---|---|---|
| GET | `/v1/livestreams` | public | 仅公开直播目录；分页 | `rate_limited` | 契约冻结/未实现 |
| GET | `/v1/livestreams/{livestreamId}` | public | 仅公开元数据 | `not_found` | 契约冻结/未实现 |
| POST | `/v1/servers/{serverId}/livestream-requests` | server-member | 仅所属服务器成员；幂等键必填 | `forbidden`, `conflict` | 契约冻结/未实现 |
| GET | `/v1/servers/{serverId}/livestream-requests` | owner-or-admin | 仅所属服务器管理；分页 | `forbidden` | 契约冻结/未实现 |
| POST | `/v1/servers/{serverId}/livestream-requests/{requestId}/decision` | owner-or-admin | 审批不可跨服务器；幂等键必填 | `forbidden`, `conflict` | 契约冻结/未实现 |
| POST | `/v1/livestreams/{livestreamId}/heartbeat` | host-or-streamer | 仅开播主机/授权推流者 | `unauthorized`, `forbidden` | 契约冻结/未实现 |
| POST | `/v1/livestreams/{livestreamId}/end` | host-or-streamer | 结束直播 | `forbidden`, `not_found` | 契约冻结/未实现 |
| POST | `/v1/livestreams/{livestreamId}/viewer-token` | authenticated-or-guest | viewer-only 能力；幂等键必填 | `forbidden`, `not_found` | 契约冻结/未实现 |
| POST | `/v1/livestreams/{livestreamId}/reports` | authenticated | 举报需记录举报者；幂等键必填 | `conflict`, `forbidden` | 契约冻结/未实现 |

### 2.8 用户资料同步

- `UserProfile`：`userId`、`displayName`、`avatarUrl|null`、`bio`、`statusMessage`、`version`（≥1，乐观并发）、`updatedAt`。
- 跨设备同步以 `version` + `updatedAt` 为准；更新须携带 `If-Match`，版本不匹配返回 `412 precondition_failed`。设备本地设置（音频设备、PTT 快捷键、主题、成员音量）不进入 v1 资料同步模型。

| 方法 | 路径 | 鉴权级别 | 权限边界 | 主要错误码 | 状态 |
|---|---|---|---|---|---|
| GET | `/v1/users/me/profile` | authenticated | 仅当前用户 | `unauthorized`, `expired` | 契约冻结/未实现 |
| PATCH | `/v1/users/me/profile` | authenticated | 仅当前用户；`If-Match` 乐观锁 | `precondition_failed`, `validation_error` | 契约冻结/未实现 |
| GET | `/v1/users/{userId}/profile` | authenticated | 仅公开资料字段 | `forbidden`, `not_found` | 契约冻结/未实现 |

---

## 3. 与 ADR-0001 / ADR-0002 的边界及五维状态逐字段核对

### 3.1 Go Host HTTP 边界（已实现，ADR-0001/0002 冻结）

- 仅监听回环 `127.0.0.1:17890`，拒绝非回环绑定；HTTP **仅**提供 `GET /healthz` 与 `GET /readyz`，所有状态/管理路径一律返回 JSON `404 {"ok":false,"error":"not_found"}`（该旧版载荷为已冻结例外，不走统一错误信封）；健康路径收到非 GET 返回 `405`。HTTP 不解析 Bearer Token，不执行管理动作。
- `/healthz`：`{"ok":true,"service":"zfvoice-host","version":"...","timestamp":"<RFC3339Nano UTC>"}`。
- `/readyz`：`{"ok":true,"ready":true}`，**只表示 Go 管理 API 存活**，不代表 LiveKit 就绪、服务器已注册或公网可达。

### 3.2 本机管理 IPC 边界（已实现，ADR-0001/0002 冻结）

- 端点：`\\.\pipe\ZFVoiceHost.Mgmt.v1`（环境变量 `ZFVOICE_PIPE_NAME` / `-pipe` 可覆盖，仅限单层合法字符集）；DACL `D:P(A;;GA;;;SY)(A;;GA;;;BA)` + `PIPE_REJECT_REMOTE_CLIENTS` + 首实例防抢占。
- 身份：服务端从内核读取 `PeerIdentity`（`user_sid`、`pid`、`image_path`、`is_system`、`is_admin`、`elevated`、`auth_method`），仅允许 `IsSystem || (IsAdmin && Elevated)`；非提权 UI 与标准用户无法访问。
- 协议：4 字节大端长度前缀 + UTF-8 JSON（`1..65536` 字节），`DisallowUnknownFields`；`hello` 握手（5s 超时）+ 32 字节随机 `session` + `server_nonce`/`client_nonce`；每连接严格递增 `seq`、随机 `id` 128 槽去重、RFC3339Nano `timestamp`（±30s 时钟窗）防重放；空闲读 5m、动作 10s、并发上限 32。
- **已实现动作：** `ping`、`host.info`、`host.status`（五维 `StatusSnapshot`）、`livekit.status`（`LiveKitStatus` 进程+健康子树）；后两者 `RequireAdmin: true` 且不接受业务参数（仅空、`null` 或 `{}`）。
- Flutter 桌面管理界面需以管理员身份运行或另建经审计的提权 broker；**不得**通过放宽管道 DACL 实现非提权访问。
- 真实控制平面注册（B-03/C-01）尚未实现，`registration.state` 如实报告 `unconfigured`；公网 HTTPS/TCP 探测不能证明 UDP 媒体可达，`public_reachability.state` 默认 `unverified`。

### 3.3 五维状态字段逐字段核对（`host.status`）

下表逐字段对照 `server/internal/hoststatus/types.go` 的 `json` tag、`docs/contracts/schemas/hostStatus.json` 与 `docs/contracts/examples/hostStatus.example.json`；由 `contract.test.mjs` 自动解析 Go 源文件校验一致（`additionalProperties: false`，必填性按 `omitempty` 核对）：

| Go 结构体 / JSON 对象 | Go `json` tag（必填标记） | 契约字段 |
|---|---|---|
| `StatusSnapshot`（根） | `schema_version`(必), `timestamp`(必), `management`(必), `livekit`(必), `registration`(必), `public_reachability`(必) | 完全一致 |
| `ManagementStatus`（`management`） | `ok`(必), `state`(必), `version`(必), `service_mode`(必), `protocol_version`(必), `uptime_seconds`(必) | 完全一致 |
| `LiveKitStatus`（`livekit`） | `managed`(必), `detail`(可选), `process`(必), `health`(必) | 完全一致 |
| `LiveKitProcessStatus`（`livekit.process`） | `state`(必), `running`(必), `pid`(必), `started_at`(可选), `restart_count`(必), `max_restarts`(必), `last_exit_at`(可选), `last_error`(可选) | 完全一致 |
| `LiveKitHealthStatus`（`livekit.health`） | `state`(必), `ready`(必), `last_checked_at`(可选), `latency_ms`(可选), `consecutive_failures`(必), `last_error`(可选) | 完全一致 |
| `RegistrationStatus`（`registration`） | `state`(必), `registered`(必), `server_id`(可选), `reason`(可选) | 完全一致 |
| `PublicReachabilityStatus`（`public_reachability`） | `state`(必), `reachable`(必), `checked_at`(可选), `target`(可选), `reason`(可选) | 完全一致 |

状态枚举（与 `types.go` 常量完全一致）：
- `management.state`: `running`；
- `livekit.process.state`: `stopped|starting|running|restarting|failed`；
- `livekit.health.state`: `unknown|checking|healthy|unhealthy|timeout`；
- `registration.state`: `unconfigured|registering|registered|failed`；
- `public_reachability.state`: `unverified|checking|reachable|unreachable`。

一致性不变量（ADR-0002）：`livekit.process.running == false ⇒ livekit.health.ready == false`；`registration.registered == true ⇒ registration.state == "registered"`；`public_reachability.reachable == true ⇒ public_reachability.state == "reachable"`；`livekit.managed == false` 表示非监管模式（区别于「监管但失败」）。状态结构完全不包含 API Key/Secret、DPAPI 密文、YAML 配置或 IPC session 令牌。

### 3.4 IPC 错误码子集（已实现）

IPC 响应使用扁平 `{"code":"...","message":"..."}`（见 `docs/contracts/schemas/ipcError.json`），代码集为规范错误码的严格子集：`bad_request`、`unsupported_version`、`unauthorized`、`forbidden`、`replay_rejected`、`expired`、`rate_limited`、`request_timeout`、`unknown_action`、`handler_error`。`server/internal/ipc/errors.go` 是该子集的权威来源，由测试自动比对。

---

## 4. 已冻结 / 后续扩展与待验证状态矩阵

| 分类 | 内容 | 契约状态 | 实现/验证状态 |
|---|---|---|---|
| Go Host 回环 HTTP | `GET /healthz`、`GET /readyz`；其他路径 404、非 GET 405 | 已冻结（ADR-0001） | **已实现 + 自动化测试通过**（A-01/A-02） |
| Go Host 受保护 IPC | `ping`、`host.info`、`host.status`、`livekit.status`；五维状态 7 个结构体字段 | 已冻结（ADR-0001/0002） | **已实现 + 自动化测试通过**（A-01/A-02）；真实 Windows 安装联调待 A-03 |
| 通用约定 | HTTPS/WSS、`/v1`、camelCase ↔ snake_case、RFC3339 UTC、UUIDv7、错误信封与 23 个错误码、cursor 分页、幂等键、Bearer、限流头、兼容策略、脱敏 | **已冻结** | 契约测试通过；各实现方待按契约开发 |
| 第 2 节全部控制平面与主机文件数据面端点（65 个操作中的 63 个） | 账户会话、OAuth、服务器注册/发现/心跳、频道成员角色、LiveKit Token、聊天与 5 GB 附件、直播目录、资料同步 | **已冻结（v1）** | **未实现**（B-03/C/E/F 等任务） |
| 主机心跳扩展指标 | CPU、内存、网络吞吐量字段的精确 schema 与采集周期 | 后续扩展/待验证 | 未冻结、未实现 |
| 聊天持久化与保留策略 | 历史保留期限、导出、删除语义（旧版仅 100 条内存缓冲） | 后续扩展/待验证 | 未冻结、未实现（E-01） |
| 多条附件/多 Range 下载/S3 兼容后端 | 单条消息多附件、多段 Range、可选对象存储 | 后续扩展/待验证 | 未冻结、未实现（E-02/E-03） |
| 分块大小与并发策略 | 默认 8 MiB、范围 1–16 MiB 为 v1 声明值；真实磁盘/带宽下的最优值与并发数 | 契约冻结、工程参数待验证 | 未实测（E-02） |
| 直播生命周期与多观看资源上限 | 审批/掉线/举报下线细节、同时观看路数与设备资源上限 | 部分冻结，运营策略待验证 | 未实现（F-02/F-03） |
| 设备本地设置同步 | 音频设备、PTT 快捷键、主题、成员音量是否跨设备同步 | 后续扩展/待验证 | 未冻结、未实现 |
| Windows 提权 broker 与安装升级 | 非提权管理 UI、UAC 交互、服务安装与回滚 | 后续扩展/待验证 | 未实现（A-03/G 阶段） |

---

## 5. 机器可读契约索引

- `docs/contracts/openapi.yaml`：OpenAPI 3.1.0 汇总文档，通过 `$ref` 组装 `paths/*.yaml` 与 `common.yaml`。
- `docs/contracts/common.yaml`：公共参数、响应头、响应模板、安全方案。
- `docs/contracts/paths/*.yaml`：按域拆分的 10 个路径文件（account/oauth/servers/channels/livekit/chat/uploads/livestreams/profile/host）。
- `docs/contracts/schemas/*.json`：25 个 JSON Schema 2020-12 资源与请求定义（含 `hostStatus.json` 五维状态、`requests.json` 请求载荷与 `ipcError.json`）。
- `docs/contracts/conventions.json`：协议版本、分页、上限、头部名、字段映射等常量唯一源。
- `docs/contracts/error-codes.json`：规范错误码与 HTTP 状态码映射唯一源。
- `docs/contracts/examples/`：60 份契约示例与 `manifest.json`。
- `docs/contracts/contract.test.mjs`：零外部依赖的契约一致性测试，运行 `node --test docs/contracts`（`package.json` 的 `main` 指向该测试文件，以兼容 Windows Node 22 的目录参数行为）。
