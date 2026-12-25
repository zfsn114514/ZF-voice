# ZFVoice 控制平面（B-02 数据模型 + B-03 Worker）

本目录包含 Cloudflare D1 迁移脚本（`migrations/`）与零依赖 Cloudflare Worker 实现（`worker/`）。

- `migrations/0001_init.sql` — 初始 D1 schema（账户/OAuth/会话、服务器与心跳、频道与服务器级权限、消息与保留、5 GB 附件与上传会话元数据、直播目录、审计日志、幂等键）。
- `migrations/0002_channel_description.sql` — 追加式 `ALTER TABLE ADD COLUMN` 示例（频道简介）。
- `migrations/0003_api_contract_alignment.sql` — 按冻结的 `docs/API_CONTRACT.md` v1 收敛（版本 3）：`v_server_directory` 派生 `online|offline`、一次性 `server_enrollment_tokens` 与可轮换 `host_tokens`（仅哈希）、`channels.max_members` 可 NULL、服务器级审核字段、guest 消息幂等与 `edited_at`、上传/直播契约枚举与申请/举报表（复合外键防跨服越权）、STUN-only ICE；含受控表重建与真实数据回填。
- `migrations/0004_account_profile_fields.sql` — 追加式账号资料列（`avatar_url`、`bio`、`status_message`、`profile_version`）供 `/v1/users/me/profile`。
- `migrations/0005_oauth_states.sql` — B-04 OAuth 表：`oauth_authorization_states`（仅存 `state_hash`、PKCE verifier、nonce、一次性消费）、`oauth_link_requests`（一次性 `linkToken` 哈希）、`oauth_idempotency_keys`（匿名 OAuth 幂等）。
- `migrations/test_migrations.py` — Python 3.13 内置 `sqlite3` + `unittest` 迁移测试（30 项）。
- `worker/` — B-03/B-04 控制平面 Worker：路由（含 5 个 OAuth 端点）、鉴权、错误契约、限流、幂等、LiveKit 短期 Token、审计与测试（`node --test`，182 项；含 Google ID token 本地 RS256 验签与 Steam OpenID 断言 fail closed 加固）。详见 [`worker/README.md`](worker/README.md)。
- 完整数据归属、字段映射、保留删除策略、索引/查询、版本化与未决问题见 [`docs/DATA_MODEL.md`](../docs/DATA_MODEL.md)。

## 本地测试

```bash
python -m unittest discover -s control-plane/migrations -v
cd control-plane/worker && node --test
```

## D1 应用迁移（远端执行前须先在 `--local` 演练）

```bash
# 以数据库名（而非 binding 名）为目标，避免绑定改名误操作
cf d1 migrations list <DATABASE_ID> --local
cf d1 migrations apply <DATABASE_ID> --local
cf d1 migrations list <DATABASE_ID>
cf d1 migrations apply <DATABASE_ID>
```

注意事项：

1. 迁移文件由 D1 CLI 作为单个隐式事务执行，禁止在 `.sql` 中写 `BEGIN` / `COMMIT` / `ROLLBACK`。
2. 迁移文件名四位序号递增；已应用的迁移文件不得修改，变更必须新增文件。
3. `schema_migrations.checksum_sha256` 覆盖 `-- @checksum-boundary:` 之前的正文；远端 apply 后 Worker 应自检版本与校验和。
4. D1 默认强制外键；`0003` 的受控表重建使用 `PRAGMA defer_foreign_keys = ON`，并按「备份 → 子表优先 DROP（避免 `ON DELETE CASCADE` 删除数据）→ 重建 → 回填 → 索引恢复 → 删除备份」执行，远端 apply 前须先在数据副本与 `--local` 演练并运行 `PRAGMA foreign_key_check`。
5. 写入时间戳统一 `strftime('%Y-%m-%dT%H:%M:%fZ','now')`（固定 3 位小数秒）；`public_endpoint`（ADR-0002 HTTPS 探测）与 `livekit_url`（WSS 信令）是两个不同端点。
