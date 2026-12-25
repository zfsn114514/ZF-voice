# ADR-0004：D1 控制平面数据归属与跨服务器约束（已接受）

- 状态：**已接受（B-02 + `0003` 对齐）**；对应任务 B-02。迁移 SQL（`0001`/`0002`/`0003`）与本地 SQLite 测试已落地并按冻结的 B-01 `docs/API_CONTRACT.md` v1 收敛；Cloudflare D1 远端 apply 与 Worker 集成尚未执行。
- 关联文档：[ARCHITECTURE.md §7 数据归属](../../ARCHITECTURE.md)、[MIGRATION_AUDIT.md](../../MIGRATION_AUDIT.md)、[DATA_MODEL.md](../../DATA_MODEL.md)、[API_CONTRACT.md](../../API_CONTRACT.md)、[ADR-0002](0002-host-livekit-status-api.md)。

## 背景

`ARCHITECTURE.md §7` 将最终存储划分标记为未完全冻结，并要求明确 D1、服务器本地存储与附件文件存储的保留、备份、删除、迁移和离线行为；`MIGRATION_AUDIT.md §14/§15/§16.5/§17` 指出旧版聊天仅为 100 条内存缓冲区、权限依赖全局 admin、缺少持久化审核与服务器级角色，且外键与级联未声明。B-01 API 契约并行开发中，需要先冻结数据层约束与命名约定。

## 决策

1. **三类数据归属：** D1 仅存全局身份、目录与元数据（含 500 字符聊天正文与显式保留期、审计与幂等键、哈希形式的注册/主机令牌）；服主 Windows 主机本地保存配置、受保护凭据、五维运行状态（ADR-0002）、审核执行状态与存储配额；附件字节（上限 5,000,000,000 字节）与分块临时文件保存在服主自托管数据卷（可选 S3 兼容后端待验证）。D1 不存文件正文、不存实时媒体、不存密钥明文；控制平面不代理文件正文或媒体。
2. **数据层强制跨服务器边界：** `channels`、`live_streams`、`livestream_requests` 声明 `UNIQUE(server_id, id)`，频道级子表使用 `(server_id, channel_id)` 复合外键；成员/白名单/申请表再叠加 `(server_id, account_id 或 applicant_account_id) → server_memberships` 复合外键；`livestream_reports` 使用 `(server_id, livestream_id) → live_streams` 复合外键。跨服务器 ID 替换在 SQLite/D1 层即被拒绝。
3. **身份与所有权唯一性：** `oauth_identities(provider, provider_subject)` 唯一防止静默重复账户；`servers.owner_account_id` 唯一实现“一账户最多一服”；`uq_server_memberships_owner` 保证每服务器唯一服主；`uq_host_tokens_active_server` 保证每服务器最多一个活跃主机令牌；`accounts.platform_role` 与 `server_memberships.role` 分离，旧全局 admin 不自动获得社区服务器所有权。
4. **显式保留而非永久历史：** 旧版 100 条内存消息不迁移为历史。`messages` 带必填 `expires_at`（默认设计 90 天）、`edited_at`、覆盖 guest 的 `idempotency_key_hash` 与软删字段；`upload_sessions`/`upload_chunks` 有过期与契约 v1 状态机；`server_enrollment_tokens` 一次性消费、`host_tokens` 可撤销轮换；`audit_logs` 追加式且通过 `ON DELETE SET NULL` + 快照在硬删后保留可追溯性。
5. **版本化与事务边界：** 采用四位序号 `.sql` 迁移文件，Wrangler/CF CLI 的 `d1_migrations` 与应用级 `schema_migrations`（含正文 SHA-256 校验和）双层版本记录；每个迁移文件由 D1 作为单个隐式事务执行，Worker 组合写入使用 `env.DB.batch`；不修改已应用迁移，约束变更通过 `0003` 受控表重建（`PRAGMA defer_foreign_keys = ON` + 备份/子表优先删除/重建/回填/索引恢复）并先在副本演练。
6. **与 B-01 API 契约 v1 收敛（权威）：** 公开 `Server.status` 由 `v_server_directory` 派生 `online|offline`，`public_endpoint`（HTTPS 探测）与 `livekit_url`（WSS 信令）为两个不同端点；`channels.description` ↔ `Channel.topic` 为已记录映射例外，`max_members` 可 NULL；服务器级审核字段 `muted_until_at`/`banned_until_at`/`nickname`；`upload_sessions`/`live_streams` 枚举收敛并新增 `livestream_requests`/`livestream_reports`；写入端统一 3 位小数秒，应用层按契约正则校验、DB CHECK 作快速防线。详见 DATA_MODEL.md §8。

## 后果与待确认

- 正面：核心安全不变量（跨服务器越权、重复账户/服务器、明文密钥、5 GB 上限、保留期、一次性令牌、契约枚举）在 DB 层可测试、可回归。
- 代价：D1 与主机侧附件/消息元数据存在双写权威同步问题（DATA_MODEL.md 假设 A8 / 未决问题 Q6）；保留期、TTL、MIME 白名单、guest 幂等作用域与旧账户映射仍需 B-03/B-04/E-01 确认；封禁/禁言的媒体授权层强制执行与心跳 sweep 执行者待 B-03。
- 风险：D1 远端对 `ALTER TABLE ADD COLUMN ... CHECK`、`PRAGMA defer_foreign_keys` 受控表重建与视图的实际行为尚未实测；目前仅通过本地 SQLite 验证，远端 apply 前须 `--local` 演练。

## 验证证据

`python -m unittest discover -s control-plane/migrations -v`：`Ran 30 tests ... OK`（Python 3.13.14 内置 `sqlite3`，内存库真实执行 `0001_init.sql`、`0002_channel_description.sql`、`0003_api_contract_alignment.sql`，含受控表重建数据保留、契约 v1 枚举/可空性/复合外键/令牌消费轮换、`schema_migrations` 版本 3 校验和）。`node --test docs/contracts`：`8/8 pass`（只读回归，确认契约未被破坏）。未进行 Cloudflare D1 远端与 Go Host 集成验证。
