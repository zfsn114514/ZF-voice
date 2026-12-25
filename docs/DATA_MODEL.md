# ZFVoice — D1 数据模型、迁移与数据归属（B-02）

**状态：** 迁移 SQL（`0001_init.sql`、`0002_channel_description.sql`、`0003_api_contract_alignment.sql`、`0004_account_profile_fields.sql`、`0005_oauth_states.sql`）与本地 SQLite 自动化测试已落地，**已按冻结的 B-01 `docs/API_CONTRACT.md` v1 收敛**；Cloudflare D1 远端/本地 `migrations apply` 尚未执行。第 8 节记录各冲突项的**决策与落地位置**及少量待 B-03/后续任务验证的未决项。

**权威依据：** `docs/API_CONTRACT.md` v1（最高权威）、`DEVELOPMENT_SPEC.md`、`ARCHITECTURE.md`（尤其 §7 数据归属）、`MIGRATION_AUDIT.md`、`AGENT_TASKS.md`、`architecture/decisions/0002-host-livekit-status-api.md`、`architecture/decisions/0004-d1-data-model.md`。迁移文件位于 `control-plane/migrations/`。

---

## 1. 数据归属边界

按 `ARCHITECTURE.md §7`，数据归属划分如下（本模型不冻结尚未验证的实现方案，只规定边界）：

| 平面 | 存储内容 | 明确禁止 |
|---|---|---|
| **Cloudflare D1**（控制平面元数据） | 全局账户与 OAuth 身份关联、会话哈希、服务器目录与限流配额、心跳在线/过期状态、频道目录与可见性/白名单、服务器级与频道级成员关系、500 字符聊天消息正文与保留元数据、附件/上传会话元数据、直播目录元数据、审计日志、幂等键 | 5,000,000,000 字节文件正文、实时音视频/屏幕共享媒体、服务器密钥/令牌明文、客户端本地设置与设备状态、服主本地配置与 DPAPI 凭据 |
| **服务器本地存储**（Go Host / Windows Service） | 本地配置、LiveKit 配置与受保护凭据（DPAPI）、服务与 LiveKit 五维运行状态（ADR-0002）、服务器身份密钥明文（仅受保护本地存储，D1 仅存 SHA-256 哈希）、主机侧权威聊天/审核执行状态、存储配额与带宽统计、分块上传的临时文件与已提交文件字节 | 将明文密钥回传 D1 或在日志/管理 API 中泄露；把控制平面目录当作最终权限判决 |
| **附件文件/对象存储**（默认服主自托管数据卷；S3 兼容后端待验证） | 按 `storage_key` 定位的附件字节（上限 5,000,000,000 字节），分块临时文件，原子提交后的对象，Range 下载源 | 通过 Cloudflare Workers / Tunnel / KV 代理数 GB 请求正文；整体载入内存 |

**控制平面数据面职责：** 只校验身份/权限、签发短期单用途上传授权并记录元数据；客户端通过 HTTPS 直接上传到所属服主主机。每次上传、续传、下载均须重新校验频道成员关系、可见性及服务器级权限。D1 与主机侧附件元数据的权威同步机制见第 9 节假设 A8 与未决问题 Q6。

**旧版行为隔离：** `MIGRATION_AUDIT.md §14` 已确认旧版 `chatMessages` 是 Durable Object 内存数组（最多 100 条，加入房间返回最近 50 条），**不是永久聊天历史，也不迁移为历史数据**。本模型的 `messages` 表是新建的、带 `expires_at` 的显式保留存储；在完成 E-01 并写明保留/导出规则前，不得宣称存在与旧版兼容的永久历史。

---

## 2. 命名、ID 与时间约定

| 约定 | DB | JSON（API 契约假设） | 数据层保证 |
|---|---|---|---|
| 字段命名 | `snake_case` | `camelCase` | 由 Worker 序列化层统一映射，见第 3 节 |
| 主键与外键 ID | `TEXT`，36 字符 UUIDv7 字符串 | 同字符串 | `CHECK (length(id) = 36 AND substr(id,15,1)='7' AND substr(id,20,1) IN ('8','9','a','b'))` |
| 时间戳 | `TEXT`，RFC3339 UTC，以 `Z` 结尾 | 同字符串（契约 §1.4 容许 1..9 位小数秒） | `CHECK (col LIKE '____-__-__T__:__:__%Z' AND substr(col,-1)='Z')`；**写入端固定 3 位小数秒**（C11） |
| 哈希/摘要 | `TEXT`，小写 64 位十六进制 | 通常不直接暴露，或按契约映射 | `CHECK (length(col)=64 AND col NOT GLOB '*[^0-9a-f]*')`；不存明文密钥/令牌 |
| 布尔 | `INTEGER` 0/1 | `boolean` | `CHECK (col IN (0, 1))` |
| 枚举 | `TEXT` | 同小写字符串 | `CHECK (col IN (...))`；已收敛至契约 v1 枚举（C2/C7/C9） |

**时间格式与比较前提（C11/C12）：** DB CHECK 只做结构快速防线，兼容契约 §1.4 的 1..9 位小数秒；**但字符串字典序等于时间序仅当同列小数秒宽度固定**。因此 B-03 起所有写入端必须统一使用 `strftime('%Y-%m-%dT%H:%M:%fZ','now')`（固定 3 位小数，如 `2026-12-25T00:00:00.000Z`）写库，使 `expires_at > created_at`、`heartbeat expires_at > now` 等 CHECK 与 sweep 比较保持正确；API 入站仍按契约正则宽容接收 1..9 位并规范化为 3 位后落库。年月日/时分秒数值合法性由应用层按契约正则校验，DB CHECK 仅作快速防线。

---

## 3. 表与 API 字段映射概览

共 **24 张表 + 1 个派生视图 `v_server_directory`**；完整 DDL 见 `control-plane/migrations/0001_init.sql`（初始）、`0002_channel_description.sql`（追加频道简介）、`0003_api_contract_alignment.sql`（契约 v1 对齐与受控表重建）、`0004_account_profile_fields.sql`（账户资料字段 `avatar_url`/`bio`/`status_message`/`profile_version`）、`0005_oauth_states.sql`（OAuth PKCE/state、待确认关联请求与 OAuth 公共幂等）。

| 表 / 视图 | 用途 | 关键唯一/约束 |
|---|---|---|
| `schema_migrations` | 迁移版本、名称、正文校验和、应用时间 | `version PK`, `name UNIQUE`；已记录版本 1/2/3/4/5 |
| `accounts` | 全局账户、资料、状态、平台运维角色 | `id PK`, `username COLLATE NOCASE UNIQUE`, `email COLLATE NOCASE UNIQUE`；`status='deleted'` 必带 `deleted_at` |
| `oauth_identities` | Google / GitHub / Steam 身份关联 | `UNIQUE(provider, provider_subject)` 防止静默重复账户；`UNIQUE(account_id, provider)`；`ON DELETE CASCADE` |
| `oauth_authorization_states` | OAuth 授权 state（仅 SHA-256 哈希）、PKCE `code_verifier`、nonce、intent 与一次性消费 | `state_hash UNIQUE`；`provider IN ('google','github','steam')`；`intent IN ('login','link')`；`consumed_at` 在 `[created_at, expires_at]` 内；link intent 必须绑定 `link_account_id` |
| `oauth_link_requests` | 新身份显式关联确认的一次性 `linkToken`（仅哈希）与待关联资料 | `token_hash UNIQUE`；`account_id` 外键 `ON DELETE CASCADE`；`consumed_at` 一次性；`expires_at > created_at` |
| `oauth_idempotency_keys` | 匿名 OAuth start/callback 的公共幂等记录 | `PK(scope, key)`；`request_hash`、`principal`；`response_body_json` 必须 `json_valid`；`expires_at > created_at` |
| `sessions` | 登录会话、过期与撤销 | `token_hash UNIQUE`（仅 SHA-256）；`expires_at > created_at`；`ON DELETE CASCADE` |
| `idempotency_keys` | 写请求幂等键与缓存响应 | `PK(scope, account_id, key)`；`request_hash`、`expires_at > created_at` |
| `servers` | 服务器目录、公开字段、配额、密钥哈希 | `owner_account_id UNIQUE`（**一个账户最多一个服务器**）；`secret_hash` 仅存 SHA-256（**兼容保留，B-03 起以 `host_tokens` 为准**）；`description`/`region`/`discovery_visible`/`livekit_url`/`ice_servers_json`/`online_user_count`；内部 `status` 仍为 `active\|suspended\|deleted` |
| `v_server_directory`（视图） | 契约 `Server` 公开视图 | `status` 由 `servers.status='active'` + `server_heartbeats(status='online' AND expires_at > now)` 派生为 `online\|offline`；同时暴露 `public_endpoint` 与 `livekit_url` 两个不同端点 |
| `server_heartbeats` | 1:1 在线/过期/恢复状态 | `server_id PK`；`last_auth_key_hash` 仅哈希；`online` 必须持有效期且 `expires_at > last_heartbeat_at` |
| `server_enrollment_tokens` | 一次性短期注册令牌（仅哈希） | `token_hash PK`；`expires_at > created_at`；`consumed_at` 必须在 `[created_at, expires_at]` 且消费时绑定 `server_id` |
| `host_tokens` | 绑定 `serverId` 的主机令牌（仅哈希）、撤销与轮换 | `token_hash UNIQUE`；`status IN ('active','revoked')`；部分唯一索引 `uq_host_tokens_active_server` 保证每服最多一个活跃令牌 |
| `channels` | 公开/私密、简介（即 `Channel.topic`）、密码哈希、白名单 | `UNIQUE(server_id, id)` 供复合 FK；`UNIQUE(server_id, name COLLATE NOCASE)`；`max_members` **可 NULL（NULL = 无限制）**；`description` ≤280 |
| `server_memberships` | 服务器级角色 `owner/admin/member` 与持久审核 | `UNIQUE(server_id, account_id)`；部分唯一索引 `uq_server_memberships_owner(server_id) WHERE role='owner'`；`muted_until_at`、`banned_until_at`、`nickname` |
| `channel_members` | 频道成员与频道级禁言截止 | `PK(server_id, channel_id, account_id)`；双复合 FK 强制同服务器 |
| `channel_whitelist` | 白名单成员 | `PK(channel_id, account_id)`；双复合 FK 强制同服务器 |
| `messages` | 500 字符聊天正文、编辑、幂等去重、保留期 | `expires_at > created_at`（非永久历史）；`edited_at >= created_at`；`UNIQUE(channel_id, sender_account_id, idempotency_key)` + 部分唯一索引 `uq_messages_idempotency_hash(channel_id, idempotency_key_hash)` 覆盖 guest 消息 |
| `attachment_metadata` | 附件名称/MIME/大小/SHA-256/存储键 | `size_bytes BETWEEN 0 AND 5000000000`；`sha256`；`status` 状态机 |
| `upload_sessions` | 5 GB 分块续传会话与上传授权哈希 | `status IN ('active','completed','aborted','expired')`；`total_size_bytes` **可 NULL**（创建时未知，complete 必填且 ≤5,000,000,000）；`total_chunks = ceil(total/chunk)`（1..16 MiB 分块，最多 597 块）；`completed` 要求 `uploaded_bytes = total_size_bytes` 且已提交附件 |
| `upload_chunks` | 已接收分块索引、大小、SHA-256 | `PK(upload_session_id, chunk_index)`；`chunk_index BETWEEN 0 AND 596`；`size_bytes <= 16777216`；`ON DELETE CASCADE` |
| `livestream_requests` | 开播申请与服主审批 | 复合 FK `(server_id, channel_id)`、`(server_id, applicant_account_id)`；`status IN ('pending','approved','rejected')`；`UNIQUE(server_id, id)` |
| `live_streams` | 跨服务器直播目录、状态、心跳、观看人数 | 复合 FK `(server_id, channel_id)`、`(server_id, request_id)`；`state IN ('requested','approved','live','ended','rejected','offline')`；`UNIQUE(server_id, id)`；`live` 要求已审批且已有心跳；`viewer_count >= 0` |
| `livestream_reports` | 直播举报 | 复合 FK `(server_id, livestream_id) REFERENCES live_streams(server_id, id)` 防跨服越权；`status IN ('pending','reviewed','dismissed')`；`UNIQUE(server_id, livestream_id, reporter_account_id)` |
| `audit_logs` | 追加式管理动作审计 | `actor_snapshot` 必填且 `json_valid`；`details_json` 若非空须 `json_valid`；FK 均 `ON DELETE SET NULL`；含新目标类型 `enrollment_token`/`host_token`/`livestream_request`/`livestream_report` |

**常见 camelCase ↔ snake_case 映射示例：**

下表以已冻结的 `docs/API_CONTRACT.md` v1 字段名为准（注意 API 使用 `userId`，而非 `accountId`）：

| JSON（API v1） | DB 列 / 派生方式 |
|---|---|
| `userId`, `ownerId`, `uploaderId`, `senderId`, `createdBy`, `applicantId`, `reviewedBy`, `reporterId` | `account_id`, `owner_account_id`, `uploader_account_id`, `sender_account_id`, `created_by_account_id`, `applicant_account_id`, `reviewed_by_account_id`, `reporter_account_id` |
| `serverId`, `channelId`, `attachmentIds`（v1 ≤1，由 `attachment_metadata.message_id` 反查）, `livestreamId`, `requestId`, `reportId` | `server_id`, `channel_id`, `message_id`, `livestream_id`, `request_id`, `id` |
| `whitelistEnabled`, `passwordRequired`（由 `password_hash IS NOT NULL` 派生）, `viewerCount`, `recoveryCount`, `sizeBytes`, `totalBytes`, `chunkSize`, `uploadedBytes`, `receivedChunkIndexes`, `maxConcurrentUsers`, `maxChannels`, `maxLivestreams`, `maxUploadBytesPerUser`, `maxDownloadBytesPerUser` | `whitelist_enabled`, `password_hash`, `viewer_count`, `recovery_count`, `size_bytes`, `total_size_bytes`（可 NULL）, `chunk_size_bytes`, `uploaded_bytes`, `upload_chunks.chunk_index`（0..596）, `max_concurrent_users`, `max_channels`, `max_live_streams`, `max_upload_bytes_per_user`, `max_download_bytes_per_user` |
| `description`（Server）, `region`, `discoveryVisible`, `iceServers`, `onlineUserCount`, `status`（Server `online\|offline`） | `servers.description`, `servers.region`, `servers.discovery_visible`, `servers.ice_servers_json`（STUN only）, `servers.online_user_count`, `v_server_directory.status` 派生 |
| `topic`（Channel）, `maxMembers`, `nickname`, `mutedUntil`, `bannedUntil`, `editedAt`, `reason`（LivestreamRequest/Report） | `channels.description`（**已记录映射例外 `description` → `topic`**）, `channels.max_members`（可 NULL）, `server_memberships.nickname`, `server_memberships.muted_until_at`, `server_memberships.banned_until_at`, `messages.edited_at`, `livestream_requests.reason` / `livestream_reports.reason` |
| `passwordHash`, `secretHash`（内部兼容）, `tokenHash`（内部）, `enrollmentToken`（仅哈希）, `hostToken`（仅哈希）, `authorizationTokenHash`（内部）, `lastAuthKeyHash`（内部）, `sha256Hex`, `requestHash`（内部）, `ipHash`（内部） | `password_hash`, `secret_hash`, `token_hash`, `server_enrollment_tokens.token_hash`, `host_tokens.token_hash`, `authorization_token_hash`, `last_auth_key_hash`, `sha256`, `request_hash`, `ip_hash` |
| `storageKey`（**内部，不向客户端暴露**）, `coverUrl`, `avatarUrl`, `livekitUrl`（**WSS 信令**）, `publicEndpoint`（**ADR-0002 公网 HTTPS 探测地址**） | `storage_key`, `cover_storage_key`, `avatar_storage_key`, `servers.livekit_url`（`wss://...`）, `servers.public_endpoint`（`https://...`）；`livekitUrl` **绝不等于** `public_endpoint`，不得互相替代 |
| `content`（消息）, `filename`（附件）, `status`（上传会话/直播/直播申请/举报） | `messages.body`, `attachment_metadata.file_name`, `upload_sessions.status`, `live_streams.state`, `livestream_requests.status`, `livestream_reports.status` |
| `createdAt`, `updatedAt`, `deletedAt`, `occurredAt`, `committedAt`, `linkedAt`, `joinedAt`, `lastSeenAt`, `expiresAt`, `heartbeatAt`, `lastHeartbeatAt`, `lastRecoveredAt`, `offlineSinceAt`, `approvedAt`, `startedAt`, `endedAt`, `reviewedAt`, `rotatedAt`, `consumedAt` | `created_at`, `updated_at`, `deleted_at`, `occurred_at`, `committed_at`, `linked_at`, `joined_at`, `last_seen_at`, `expires_at`, `heartbeat_at`, `last_heartbeat_at`, `last_recovered_at`, `offline_since_at`, `approved_at`, `started_at`, `ended_at`, `reviewed_at`, `rotated_at`, `consumed_at` |

---

## 4. 权限边界与跨服务器约束

1. **平台运维与社区角色分离：** `accounts.platform_role` 仅 `user`/`operator`；社区权限全部在 `server_memberships(server_id, account_id, role)` 内。`MIGRATION_AUDIT.md §15/§17.1` 已确认旧版全局 `voice_users.role='admin'` 不得自动映射为所有社区服务器所有权。
2. **跨服务器 ID 替换的数据层防御：** `channels` 声明 `UNIQUE(server_id, id)`，`live_streams` / `livestream_requests` 声明 `UNIQUE(server_id, id)`；`channel_members`、`channel_whitelist`、`messages`、`attachment_metadata`、`upload_sessions`、`live_streams`、`livestream_requests` 全部携带 `server_id` 并通过 `FOREIGN KEY (server_id, channel_id) REFERENCES channels(server_id, id)` 绑定；`channel_members` / `channel_whitelist` / `livestream_requests` 额外通过 `(server_id, account_id 或 applicant_account_id) REFERENCES server_memberships(server_id, account_id)` 绑定；`livestream_reports` 通过 `(server_id, livestream_id) REFERENCES live_streams(server_id, id)` 绑定，`live_streams` 通过 `(server_id, request_id) REFERENCES livestream_requests(server_id, id)` 绑定。仅替换 `channelId`、`serverId`、`requestId` 或 `livestreamId` 会在 SQLite/D1 层直接触发 `FOREIGN KEY constraint failed`，不依赖客户端标记或应用层记忆。
3. **一个账户一个服务器 / 一个服务器一个服主 / 一个服务器一个活跃主机令牌：** `servers.owner_account_id UNIQUE`、`uq_server_memberships_owner` 与 `uq_host_tokens_active_server` 部分唯一索引。
4. **访客与服务器级审核（C5/C6）：** `guest` 是契约 `Member.role` 的只读/受限角色，**不写入 `server_memberships` 或 `channel_members`**，由服务端签发受限凭据；guest 消息以 `sender_account_id IS NULL` + `idempotency_key_hash` 实现幂等去重。服务器级 `muted_until_at`、`banned_until_at` 持久化在 `server_memberships`，封禁/禁言必须在 LiveKit 短期 Token 与文件访问授权层强制执行，不能仅依赖客户端隐藏按钮。
5. **服务端强制校验：** 目录可见不等于授权；所有敏感操作、LiveKit 短期 Token 签发、上传授权和下载都必须由服务端重新验证身份、账户状态、服务器级角色与频道成员/白名单/密码。`host_tokens` 与心跳路径 `serverId` 必须一致；B-03 起主机鉴权以 `host_tokens` 为唯一权威，不再读取 `servers.secret_hash`。

---

## 5. 保留与删除策略

| 数据 | 保留/过期 | 删除行为 |
|---|---|---|
| `messages` | **默认设计值 90 天**（`expires_at` 必填，`> created_at`；待 E-01 确认）。旧版 100 条内存缓冲区不迁移为历史。 | 软删 `status='deleted'` + `deleted_at`；定期按 `expires_at < now` 物理清除；删除消息时关联 `attachment_metadata.message_id` 置 NULL。 |
| `attachment_metadata` | 与消息保留期联动（具体天数待 E-01/E-03 确认）；`0 <= size_bytes <= 5000000000`。 | 标记 `status='deleted'`；服务器本地按 `storage_key` 清理实际字节并释放配额；元数据保留至审计/保留期满。 |
| `upload_sessions` / `upload_chunks` | 短期会话（**建议 24 小时**，待 E-02 确认）；契约状态机 `active → completed`，旁路 `aborted` / `expired`；`total_size_bytes` 创建时可为 NULL，`/complete` 必填且 ≤5,000,000,000。 | 过期标记 `status='expired'`，主机清理临时分块文件；`ON DELETE CASCADE` 删除分块元数据。 |
| `sessions` | `expires_at` 强制；撤销写 `revoked_at` + `revoked_reason`。 | 账户停用/封禁/删除时级联撤销；认证查询须同时校验未撤销、未过期、账户 `active`。 |
| `server_enrollment_tokens` / `host_tokens` | 注册令牌一次性短期（`expires_at`），消费写 `consumed_at`；主机令牌可设 `expires_at`，轮换写 `status='revoked'` + `rotated_at`。 | 仅存 SHA-256 哈希；服务器删除时 `ON DELETE CASCADE`。 |
| `server_heartbeats` | `expires_at` 由心跳周期决定；D1 无定时触发器，由 Worker 定期 sweep 标记 `expired`。`v_server_directory.status` 据此派生 `online\|offline`。 | 恢复心跳时 `status='online'`、`recovery_count+1`、`last_recovered_at` 更新；不保存长期心跳历史（历史指标另存主机/监控系统）。 |
| `livestream_requests` / `live_streams` / `livestream_reports` | 申请 `status pending\|approved\|rejected`；直播 `state requested\|approved\|live\|ended\|rejected\|offline`；举报 `status pending\|reviewed\|dismissed`。 | 直播 `heartbeat_at` + `expires_at` 过期 sweep 转 `state='offline'`、`ended_at`；仅 `state='live' AND expires_at > now` 进入公开目录；审批撤销须与结束同事务。 |
| `audit_logs` | 追加式，**建议保留 365 天**（待确认）；禁止记录密钥、令牌或原始 IP（`ip_hash`）。 | 应用不做 UPDATE/DELETE；按保留期归档/清除。硬删账户/服务器/频道时 FK `ON DELETE SET NULL`，`actor_snapshot`、`target_id`、`details_json` 保留历史可追溯性。 |
| `idempotency_keys` / `messages.idempotency_key_hash` | 幂等键短期（**建议 24 小时**，契约 §1.8 为 86400 秒）；guest 消息同样按 `idempotency_key_hash` 去重。 | 按 `expires_at` 清理。 |

**硬删除级联矩阵：** 删除 `accounts` → 级联 `oauth_identities`、`sessions`、`idempotency_keys`、`servers`（含 `server_heartbeats`、`server_enrollment_tokens`、`host_tokens`、`channels`、`server_memberships`、`channel_members`、`channel_whitelist`、`messages`、`attachment_metadata`、`upload_sessions`、`upload_chunks`、`livestream_requests`、`live_streams`、`livestream_reports`）及其他 `server_memberships`、`livestream_reports`；删除 `channels` → 级联上述频道级子表；`audit_logs` 通过 `SET NULL` 与快照字段存活。软删除通过 `status='deleted'` + `deleted_at` 表达，不改变外键级联规则；软删除的服务器仍占用 `owner_account_id UNIQUE` 槽位，恢复或转移流程待 C-01 明确。

---

## 6. 索引与常见查询

索引清单见 `0001_init.sql` 末尾与 `0003_api_contract_alignment.sql`（`idx_*` + `uq_*` 部分唯一索引 + `v_server_directory` 视图）。典型查询：

```sql
-- 有效会话（认证中间件）
SELECT s.account_id, a.platform_role FROM sessions s
JOIN accounts a ON a.id = s.account_id
WHERE s.token_hash = ? AND s.revoked_at IS NULL AND s.expires_at > ? AND a.status = 'active';

-- OAuth 登录冲突判定：有结果且 account_id 不同 → 拒绝静默关联，走显式账户关联流程
SELECT account_id FROM oauth_identities WHERE provider = ? AND provider_subject = ?;

-- 服务器发现（派生 status online|offline；discovery_visible 过滤；livekit_url 与 public_endpoint 分离）
SELECT server_id, name, description, region, status, livekit_url, ice_servers_json, online_user_count, last_heartbeat_at
FROM v_server_directory
WHERE status = 'online' AND discovery_visible = 1;

-- 一次性注册令牌消费与主机令牌轮换（均在 env.DB.batch 同事务内）
UPDATE server_enrollment_tokens SET consumed_at = ?
WHERE token_hash = ? AND consumed_at IS NULL AND expires_at > ?;
UPDATE host_tokens SET status = 'revoked', rotated_at = ? WHERE server_id = ? AND status = 'active';

-- 心跳过期 sweep 与恢复
UPDATE server_heartbeats SET status = 'expired', offline_since_at = expires_at, updated_at = ?
WHERE status = 'online' AND expires_at < ?;
UPDATE server_heartbeats SET status = 'online', last_heartbeat_at = ?, expires_at = ?,
  offline_since_at = NULL, recovery_count = recovery_count + 1, last_recovered_at = ?,
  last_auth_key_hash = ?, updated_at = ? WHERE server_id = ?;

-- 消息历史分页（通道+状态+时间索引）、编辑与过期清理
SELECT id, sender_account_id, body, edited_at, created_at FROM messages
WHERE channel_id = ? AND status = 'active' AND expires_at > ? AND created_at < ?
ORDER BY created_at DESC LIMIT ?;
DELETE FROM messages WHERE expires_at < ?;

-- 直播广场与上传续传（契约 v1 状态）
SELECT id, server_id, channel_id, title, cover_storage_key, viewer_count
FROM live_streams
WHERE state = 'live' AND expires_at > ?
ORDER BY heartbeat_at DESC LIMIT ?;
SELECT chunk_index, size_bytes FROM upload_chunks WHERE upload_session_id = ? ORDER BY chunk_index;
```

**使用原则：** 所有参数化绑定；避免 `SELECT *`；范围/排序字段优先使用复合索引最左前缀；schema 变更后可在 D1 执行 `PRAGMA optimize` 更新查询计划统计。

---

## 7. 版本化、幂等、事务、备份与恢复

### 7.1 版本化与幂等

- **双层记录：** Wrangler / `cf d1 migrations apply` 自动维护 `d1_migrations`（绑定到具体数据库，默认目录 `migrations`，可用 `migrations_dir` 配置）；应用另维护 `schema_migrations(version, name, checksum_sha256, applied_at, notes)` 供 Worker 启动自检与审计。
- **校验和定义：** 文件内 `-- @checksum-boundary:` 之前全部正文的 SHA-256（小写十六进制）。**已应用的迁移文件禁止修改**；任何变更必须新增迁移文件，否则自检应报错。
- **命名：** `NNNN_short_description.sql`，四位数字递增，例如 `0001_init.sql`、`0002_channel_description.sql`、`0003_api_contract_alignment.sql`、`0004_account_profile_fields.sql`、`0005_oauth_states.sql`。创建可用 `cf d1 migrations create <message>`（或 `wrangler d1 migrations create`）；apply 时优先使用**数据库名**而非 binding 名，避免绑定改名误操作。
- **幂等层级：** `0001_init.sql` 全部 DDL 使用 `CREATE TABLE/INDEX IF NOT EXISTS`、版本行使用 `INSERT OR IGNORE`，裸重复执行安全；`0002`/`0003`/`0004` 包含 `ALTER TABLE ADD COLUMN`，`0005` 包含 `CREATE TABLE/INDEX IF NOT EXISTS` 与 `INSERT OR IGNORE`，SQLite/D1 **没有 `ADD COLUMN IF NOT EXISTS`**，其幂等依赖版本记录跳过（与 D1 CLI 行为一致）。测试通过 `force=True` 显式证明这一差异。
- **0003 受控表重建：** 为把 `channels.max_members`、`upload_sessions.total_size_bytes` 收敛为可 NULL 并更换 CHECK/枚举，`0003` 使用 D1 兼容的 `PRAGMA defer_foreign_keys = ON`（`foreign_keys` 保持 ON）：先将 9 张受影响表数据备份到 `_b02_*_backup`，按子表→父表顺序 `DROP TABLE`（使 `ON DELETE CASCADE` 无子行可删），再按契约 v1 DDL 重建、映射旧枚举回填、重建全部索引、删除备份表并 `PRAGMA defer_foreign_keys = OFF`。`test_controlled_rebuild_preserves_data_indexes_and_maps_legacy_enums` 用 `0002` 后的真实数据验证行数、字段、枚举迁移、`PRAGMA foreign_key_check` 与 `PRAGMA quick_check`。

### 7.2 D1 / SQLite `ALTER TABLE` 限制

| 操作 | 支持情况与限制 |
|---|---|
| `ADD COLUMN` | 支持，但 `NOT NULL` 必须提供**非空常量 DEFAULT**；不能添加 `PRIMARY KEY` / `UNIQUE`；新增 `CHECK` 不得引用其他列；不能添加 `CURRENT_TIME` 等非常量默认值；无 `IF NOT EXISTS`。`0002` 遵循该子集。 |
| `DROP COLUMN` | SQLite 3.35+ 支持，但不能删除被 PRIMARY KEY、UNIQUE、索引、外键或 CHECK 引用的列。 |
| `RENAME COLUMN` / `RENAME TABLE` | 支持，会重写 schema 中的引用；受 `PRAGMA legacy_alter_table` 影响，需防止触发器/索引引用漂移。 |
| 修改列类型、增改 CHECK/FK/UNIQUE/PK | **不支持直接 ALTER**。须表重建：`CREATE TABLE new` → `INSERT INTO new SELECT ...` → `DROP TABLE old` → `ALTER TABLE new RENAME TO old` → 重建索引/触发器 → `PRAGMA foreign_key_check` 校验。 |

D1 默认强制外键（等价于每事务 `PRAGMA foreign_keys = ON`），且 PRAGMA 仅作用于当前事务；表重建时可在迁移事务开头使用 `PRAGMA defer_foreign_keys = ON` 延迟检查至事务结束，**注意 CASCADE 在 defer 期间仍会执行**，可能意外删除子行，必须先在本地数据副本验证行数并运行 `PRAGMA foreign_key_check`，不要用 `defer_foreign_keys = OFF` 绕过校验（Cloudflare D1 文档明确警告会丢弃未解决的违规）。

### 7.3 事务与部分失败回滚

- D1 管理事务，Worker Binding / REST API **拒绝显式** `BEGIN`、`COMMIT`、`END`、`ROLLBACK`、`SAVEPOINT`、`RELEASE`。迁移文件由 Wrangler/CF CLI 作为**单个隐式事务**执行，任一条语句失败整体回滚（测试覆盖 DDL+DML 混合失败回滚）。
- Worker 多语句业务写入必须用 `env.DB.batch([...])` 在同一个 SQLite 事务中提交；条件状态转移优先用单条 `UPDATE ... WHERE ... RETURNING ...`（例如并发注册、心跳恢复、幂等键占用）；禁止“先 SELECT 再逐条写入”的非原子模式而不加唯一约束兜底。
- `test_migrations.py` 在连接上关闭 Python 隐式事务（`isolation_level=None`）并显式 `BEGIN/COMMIT/ROLLBACK`，以等价方式验证迁移与业务事务的原子性。

### 7.4 备份与恢复原则

1. 变更前用 `wrangler d1 export` 导出并保存 `schema_migrations` 校验和；远端生产 apply 前必须先通过 `--local` 与生产数据副本演练。
2. D1 支持时间点恢复（PTR）；恢复后必须核对 `d1_migrations` 与 `schema_migrations` 一致，并运行 `PRAGMA foreign_key_check`、`PRAGMA quick_check`。
3. **D1 备份不包含**服主本地配置/凭据和 5 GB 附件字节；服务器本地存储与附件数据卷须独立备份，并在恢复时核对 `storage_key` 与 `attachment_metadata` 的一致性（孤儿文件/缺失文件检测）。
4. 恢复/回滚不得把真实密钥、OAuth Secret、会话 Token 或个人数据写入仓库、日志或测试快照；迁移版本必须与 Go Host、LiveKit 与客户端协议版本兼容（见 ADR-0002 对五维状态的边界说明）。

---

## 8. 与 B-01 API 契约 v1 的对齐：决策与落地位置

权威为 **`docs/API_CONTRACT.md` v1**，由增量迁移 `control-plane/migrations/0003_api_contract_alignment.sql`（版本 3）把 D1 收敛到契约；A1–A12 假设与 C2–C12 冲突项均已按主线程决策落地。

### 8.1 对齐假设（A1–A12）落地位置

| # | 假设 | 决策与落地位置 | 状态 |
|---|---|---|---|
| A1 | JSON `camelCase` ↔ DB `snake_case`，Worker 映射 | 第 3 节映射表；`description` → `topic` 为已记录映射例外 | 已收敛 |
| A2 | ID 统一 36 字符 UUIDv7 小写字符串 | `0001` 各表 `id` CHECK；与契约 §1.5 正则一致 | 已收敛（旧账户 ID 转换属 B-04） |
| A3 | 时间统一 RFC3339 UTC `Z` | DB CHECK + 写入端固定 3 位小数秒（C11） | 已收敛 |
| A4 | 幂等键 `scope + userId + key`，保留 24h | `idempotency_keys` + `messages.idempotency_key_hash`（guest 覆盖） | 已收敛（scope 命名待 B-03 定） |
| A5 | 重复 OAuth 身份返回 `409 conflict` | `UNIQUE(provider, provider_subject)` | 已收敛 |
| A6 | 一账户最多一服务器；一服务器一 owner | `servers.owner_account_id UNIQUE` + `uq_server_memberships_owner` | 已收敛（软删/转移待 C-01） |
| A7 | 心跳 TTL 与在线判定由 `expires_at` 驱动 | `v_server_directory.status` 派生 `online\|offline`（C2） | 已收敛 |
| A8 | `attachment_metadata` 存目录/审计索引；主机侧权威副本 | 双写归属与对账机制待 Q6；D1 绝不存/代理正文 | 待 B-03/Q6 验证 |
| A9 | 聊天消息 500 字符上限、带保留期的可选持久化历史 | `messages.body <= 500`、`expires_at` 必填、`edited_at` | 已收敛（保留天数待 E-01） |
| A10 | 附件 ≤5,000,000,000 字节；分块 ≤16,777,216 字节 | `attachment_metadata.size_bytes`、`upload_sessions`/`upload_chunks` CHECK（默认 8 MiB，索引 0..596） | 已收敛 |
| A11 | 平台运维员 ≠ 服务器服主；访客由服务端签发受限凭据 | `accounts.platform_role` vs `server_memberships.role` + 持久审核字段（C5） | 已收敛 |
| A12 | 直播申请/审批/心跳/举报双模型 + 举报表 | `livestream_requests`、`live_streams`、`livestream_reports`（C9） | 已收敛 |

### 8.2 冲突项收敛结果（C2–C12，决策与落地位置）

| # | 契约 v1 要求 | 决策与落地位置（含测试） | 状态 |
|---|---|---|---|
| C2 | `Server.status` 仅 `online\|offline`；`description`、`region`、`discoveryVisible`、`livekitUrl`、`iceServers`（仅 STUN）、`onlineUserCount` | `0003` 为 `servers` 增 6 列；`servers.status` 保留内部 `active\|suspended\|deleted` 供运维，公开 `status` 由 `v_server_directory` 基于 `servers.status='active'` + `server_heartbeats(status='online' AND expires_at > now)` 派生；**`public_endpoint`（ADR-0002 公网 HTTPS 探测地址）与 `livekit_url`（WSS 信令地址）是两个不同端点，不得互相替代**。`livekit_url` CHECK `GLOB 'wss://*'`，`ice_servers_json` CHECK STUN-only（不含 `turn:`）。见 `test_c2_derived_status_distinct_endpoints_and_stun_only` | 已实现并测试通过 |
| C3 | 一次性 `enrollmentToken`、绑定 `serverId` 的 `hostToken`、`rotate-host-token` | `0003` 新增 `server_enrollment_tokens`（`token_hash PK`、`server_id`（可空预分配，消费时必填）、`consumed_at`、`expires_at`；仅哈希）与 `host_tokens`（`server_id`、`token_hash UNIQUE`、`status active\|revoked`、`expires_at\|null`、`rotated_at`、`created_at`；仅哈希）+ `uq_host_tokens_active_server`。**`servers.secret_hash` 保留兼容但 B-03 起以 `host_tokens` 为唯一权威，避免双源**。见 `test_c3_enrollment_token_one_time_consumption`、`test_c3_host_token_rotation_and_single_active_credential` | 已实现并测试通过 |
| C4 | `Channel.topic`、`passwordRequired`、`maxMembers\|null` | `0002` 的 `channels.description` 即 `Channel.topic` 的 DB 列，Worker 映射 `description` → `topic`（**已记录映射例外**），`0003` 重建表将 CHECK 收紧到 ≤280；受控表重建使 `channels.max_members` **允许 NULL（NULL = 无限制，默认仍为 100）**，完整保留外键与数据。见 `test_c4_nullable_max_members_and_topic_mapping`、`test_controlled_rebuild_preserves_data_indexes_and_maps_legacy_enums` | 已实现并测试通过 |
| C5 | `Member` 含 `mutedUntil\|null`、`bannedUntil\|null`、`nickname\|null`；`/bans`、`/mutes` 持久化服务器级审核 | `0003` 为 `server_memberships` 增 `muted_until_at`、`banned_until_at`、`nickname`；`guest` 不写成员表而由服务端签发受限凭据；封禁/禁言在媒体授权层强制执行（B-03 业务）。见 `test_c5_server_level_moderation_fields_and_guest_exclusion` | DB 已实现并测试通过；媒体层执行待 B-03 |
| C6 | `ChatMessage.content`、`editedAt\|null`；guest 可发消息 | `0003` 为 `messages` 增 `edited_at`（`>= created_at`）与 `idempotency_key_hash`，并建部分唯一索引 `uq_messages_idempotency_hash(channel_id, idempotency_key_hash)` 覆盖 `sender_account_id IS NULL` 的 guest 消息；`content`↔`body` 映射保留。见 `test_c6_edited_at_and_guest_message_idempotency` | 已实现并测试通过 |
| C7 | `UploadSession.status active\|completed\|aborted\|expired`；`totalBytes\|null`；分块索引 0..596 | `0003` 重建 `upload_sessions`：枚举收敛为契约 4 值（旧 `initiated/uploading/finalizing`→`active`、`committed`→`completed`）；`total_size_bytes` 与 `total_chunks` 可 NULL（创建时未知，`/complete` 必填且 ≤5,000,000,000 且 `uploaded_bytes = total_size_bytes`）；`chunk_size_bytes 1..16 MiB`（默认 8 MiB）、`upload_chunks.chunk_index 0..596`。见 `test_c7_contract_enum_null_total_5gb_boundary` | 已实现并测试通过 |
| C9 | `Livestream.state requested\|approved\|live\|ended\|rejected\|offline` + 独立申请/举报表 | `0003` 新增 `livestream_requests`、`livestream_reports`（复合外键防跨服越权），重建 `live_streams` 为单一 `state` 枚举 + `UNIQUE(server_id, id)` + 复合 FK `(server_id, request_id)`；旧 `approval_status`/`stream_status` 按映射回填。见 `test_c9_livestream_requests_reports_and_composite_fks` | 已实现并测试通过 |
| C11 | RFC3339 小数秒 1..9 位可选 | 写入端统一 `strftime('%Y-%m-%dT%H:%M:%fZ','now')` 固定 3 位小数秒；API §1.4 保持宽容接收 1..9 位并规范化；DB CHECK 仅结构校验，同列固定宽度保证字典序与时间序一致（见 §2、§7.1） | 决策已落地并文档化；B-03 写入端须遵循 |
| C12 | 契约正则校验年月日/时分秒数值合法 | 应用层按契约正则校验（权威），DB CHECK 作为快速防线（如 `livekit_url` WSS、ICE 不含 `turn:`、UUIDv7、64 位哈希、枚举） | 决策已落地并文档化；B-03 应用层校验待实现 |

### 8.3 仍未决项（待 B-03 / 后续任务验证）

1. **Q6 D1 与主机侧附件/消息元数据权威同步：** 写入顺序、对账与孤儿清理机制待定；D1 绝不代理文件正文。
2. **Q9 直播观看人数与审批权威：** 观看人数由服主 LiveKit 上报还是控制平面聚合、审批/撤销与 `live` 状态原子性待 F-02 确认。
3. **心跳 sweep 执行者与 `public_endpoint` SSRF 校验：** Worker 周期 sweep 的调度实现、`public_endpoint` 的 HTTPS 探测与 ADR-0002 `registration`/`public_reachability` 状态对接待 B-03/C-01。
4. **guest 幂等作用域与凭据载体：** `idempotency_key_hash` 已提供 guest 去重能力，但 `scope` 命名细节与 guest 受限凭据签发待 B-03 定。
5. **D1 远端兼容性与业务层强制：** `0003` 的受控表重建、`PRAGMA defer_foreign_keys` 与 `v_server_directory` 视图尚未在 `wrangler/cf d1 migrations apply --local` 实测；封禁/禁言的媒体授权层强制执行待 B-03。

---

## 9. 未决问题清单

1. **Q1 消息保留期与导出：** 默认 90 天仅为设计假设；需 E-01 确认保留期限、是否提供导出、删除后是否可恢复。
2. **Q2 审计保留期与脱敏：** 365 天、归档介质与 `details_json` 禁止字段清单待 C-03/运维确认。
3. **Q3 上传会话/幂等键 TTL：** 24 小时为建议值，需结合 5 GB 弱网续传时长与 E-02 实验确定。
4. **Q4 旧版 MIME 白名单：** `MIGRATION_AUDIT.md §10.2/§12` 列出 JPEG/PNG/WebP/GIF/PDF/text/plain/ZIP/旧版 Office/OOXML/MP3/MP4 与二进制签名校验；DB 只校验长度，已在 E-02 应用层落实：`filetransfer.DefaultMIMEValidator` 保留完整白名单与扩展名匹配，`DefaultContentValidator` 在写入块 0 与完成时校验二进制魔数（`text/plain` 按 MIME 接受），不得缩减格式。
5. **Q5 旧账户与身份迁移映射：** 旧 `voice_users`、`voice_identities`、`voice_sessions` 到新表的一次性迁移脚本、密码哈希重评估（PBKDF2 迭代约束）与冲突处理待 B-04 设计。
6. **Q6 D1 与主机侧附件/消息元数据权威同步：** `ARCHITECTURE.md §7` 要求“在服务器权威聊天数据中保存附件元数据”，而 D1 也存 `attachment_metadata`；需确定写入顺序、对账和孤儿清理机制。
7. **Q7 心跳 TTL 与 sweep 执行者：** 由哪个 Worker/计划任务周期执行过期 sweep，以及 `public_endpoint` 的 SSRF 安全校验与 ADR-0002 `registration`/`public_reachability` 状态对接（B-03/C-01）。
8. **Q8 软删除与唯一槽位：** 软删除服务器仍占用 `owner_account_id UNIQUE`；是否允许“先软删再建新服”或必须先硬删/转移待 C-01 决定。
9. **Q9 直播观看人数与审批权威：** 观看人数由各服主 LiveKit 上报还是控制平面聚合，审批/撤销与 `live` 状态原子性待 F-02 确认。
10. **Q10 远端 D1 兼容性验证：** `0002` 的 `ALTER TABLE ADD COLUMN ... CHECK` 与 `0003` 的受控表重建、`PRAGMA defer_foreign_keys`、`v_server_directory` 视图需在 `wrangler/cf d1 migrations apply --local` 实测后才能在远端执行；本机仅完成 Python 3.13 内置 `sqlite3` 验证。

---

## 10. 验证与实现状态

- **已实现：** `0001_init.sql`、`0002_channel_description.sql`、`0003_api_contract_alignment.sql`、`0004_account_profile_fields.sql`、`0005_oauth_states.sql`（24 张表 + `v_server_directory` 视图，`schema_migrations` 版本 1/2/3/4/5 与真实正文 SHA-256 校验和）；C2–C12 的数据库层收敛；`0004` 为 `accounts` 增加契约资料字段 `avatar_url`、`bio`、`status_message`、`profile_version`（不新增表，B-03 profiles 路由依赖）；`0005` 新增 OAuth 授权状态、待确认关联请求与公共幂等表（B-04 oauth 路由依赖，仅存 state/linkToken 的 SHA-256 哈希）。
- **已测试通过：** `python -m unittest discover -s control-plane/migrations -v` → `Ran 30 tests ... OK`（Python 3.13.14，内存 SQLite，外键强制开启，真实执行全部 5 个迁移文件）。覆盖原有 19 项 + 全部版本校验和与幂等、0004 账户资料列、0005 OAuth 表约束、0002 后真实数据受控重建与旧枚举迁移、派生 `Server.status` 与端点分离/STUN-only、一次性注册令牌消费、主机令牌唯一活跃与轮换、NULL `maxMembers`/`totalBytes`、服务器级审核字段、guest 消息幂等与 `editedAt`、契约上传枚举与 5 GB/索引 0..596 边界、直播申请/举报复合外键、审计新目标类型。契约只读回归 `node --test docs/contracts` → `8/8 pass`。
- **仅静态检查通过：** 迁移 SQL 对 D1/SQLite 语法子集的兼容性（无显式 BEGIN/COMMIT，`PRAGMA defer_foreign_keys` 受控使用）与 `docs/API_CONTRACT.md` v1 字段/枚举逐项对照；未连接真实 D1 执行。
- **未测试：** Cloudflare D1 远端/本地 Worker 绑定执行（`wrangler`/`cf` 未安装，且未连接真实 D1 数据库）；Go Host 与 Worker 的集成读写；真实 5 GB 文件流式上传与 Range 下载。
- **仍未实现（不在 B-02 范围）：** Worker API 路由与鉴权/介质授权（B-03）、OAuth 回调与旧账户迁移（B-04）、服务器/频道/权限管理业务（C-01/C-02/C-03）、聊天与 5 GB 数据传输服务（E-01/E-02/E-03）、直播业务（F-02）。
