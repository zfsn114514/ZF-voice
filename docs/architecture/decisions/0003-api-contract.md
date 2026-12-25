# ADR-0003：跨平台 API 契约冻结与兼容策略

- 状态：已接受（契约冻结并通过一致性测试；控制平面与主机文件服务端点仍未实现）
- 关联任务：B-01（定义跨平台 API 契约）；与 B-02（D1 数据模型）并行开发
- 前置决策：[ADR-0001](0001-local-management-ipc.md)、[ADR-0002](0002-host-livekit-status-api.md)
- 权威文档：[API_CONTRACT.md](../../API_CONTRACT.md)、`docs/contracts/`

## 背景

Windows / Android / Web 客户端、Go Host 与 Cloudflare Worker 需要共享同一套字段语义、鉴权与错误模型，否则各端会各自发明字段并导致权限与数据归属分歧。同时 A-01/A-02 已在 Go Host 侧冻结了本机 IPC 与五维状态 JSON 结构，新契约必须与之精确衔接，不能借机重命名既有字段。

## 决策

1. **ID 统一 UUIDv7（RFC 9562 小写连字符字符串）**：时间有序以适配 B-02 的 D1/SQLite `TEXT` B-Tree 主键与游标分页，避免 UUIDv4 随机写入的索引分裂，同时支持跨 Worker/Go/Dart/JS 无协调生成；会话、主机、注册与上传授权 Token 为不透明字符串，作为例外。
2. **字段与时间格式**：HTTP/文件数据面 JSON 统一 camelCase、时间统一 RFC3339 UTC（`Z`）；B-02 数据库列统一 snake_case 并由数据访问层显式映射。ADR-0001/0002 已冻结的 IPC/健康检查 `snake_case` json tag 属于明确例外，逐字段保留并与 `server/internal/hoststatus/types.go`、`server/internal/httpapi/server.go` 由自动化测试核对。
3. **传输与平面隔离**：控制平面 HTTPS `/v1`；LiveKit WSS 直连服主 SFU（仅 STUN、无 TURN）；5 GB 附件通过短期单用途授权直连服主主机 HTTPS `/v1/host/*`，控制平面不代理媒体或文件正文；Go Host HTTP 仅回环只读 `/healthz`、`/readyz`，所有管理动作走受保护 IPC。
4. **通用机制**：统一错误信封 `{error:{code,message,details,requestId}}` 与 23 个规范错误码（IPC 为其中 10 个码的严格子集）；cursor + limit（默认 20，上限 100）；`Idempotency-Key`（UUIDv7，24h 重放窗口）；`Authorization: Bearer`；`X-RateLimit-*` 与 `Retry-After`；`X-Protocol-Version` 协商。
5. **兼容策略**：同版本内仅允许向后兼容的新增字段/枚举值，客户端必须忽略未知字段；破坏性变更必须递增路径版本并提供并行支持窗口；IPC 五维状态结构变更需新增 ADR 并递增 `schema_version`。
6. **机器可读与可验证**：以 `openapi.yaml`（3.1，按域 `$ref` 组装）、`schemas/*.json`（2020-12）、`conventions.json`、`error-codes.json` 为唯一常量源；`contract.test.mjs` 用 Node 内置 `node:test` 校验 Schema 合法性、内部 `$ref`、全部示例、错误码集合、路径方法唯一性、分页/版本/幂等/限流头一致性，以及 `host.status` 示例与 Go 结构体的逐字段一致性。

## 后果与边界

- 契约冻结覆盖 v1 全部 65 个操作（其中 2 个回环健康检查已实现，63 个控制平面/文件数据面操作未实现）；不得将契约冻结描述为功能已实现。
- 主机心跳扩展指标、聊天持久化保留策略、多附件/多 Range、直播运营与多观看资源上限、设备本地设置同步等标为后续扩展/待验证，不纳入本次冻结。
- B-02 必须遵循 camelCase↔snake_case 映射与 UUIDv7 主键；B-03 及各实现任务必须以本契约作为路由与响应校验依据，不得私自增改字段或错误码。

## 验证

- `node --test docs/contracts`：8/8 通过（零外部依赖，Node 22.23.4）。
