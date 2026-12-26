# ZFVoice — Agent 开发任务与执行指南

**用途：** 供 Codex、Claude Code、Gemini CLI 或其他代码 Agent 阅读，作为本仓库持续开发的执行入口。  
**配套文档：** `DEVELOPMENT_SPEC.md`、`ARCHITECTURE.md`、`MIGRATION_AUDIT.md`、`LIVEKIT_HOSTING.md`。  
**状态：** 初始任务路线图；任务状态必须以仓库当前代码、测试和 CI 结果为准。

---

## 1. Agent 的首要任务

Agent 应先完整阅读本文件及配套文档，再检查仓库当前代码和 GitHub Actions 状态。不得仅凭本文件中的任务顺序推断某项功能已经完成。

开发目标是交付一个独立发布的 ZFVoice 跨平台应用，保留旧版 ZFVoice 已有功能，并实现规格说明中明确列出的新能力。Agent 不只是生成代码，还必须完成必要的测试、文档和迁移记录。

**需求权威顺序：**

1. 用户在当前任务中明确提出的最新要求。
2. `docs/DEVELOPMENT_SPEC.md` 中已确认的产品需求和保护原则。
3. `docs/ARCHITECTURE.md` 中已确认的架构边界。
4. `docs/MIGRATION_AUDIT.md` 中旧版真实行为和迁移要求。
5. 本文件中的任务拆分与建议顺序。

若文档相互矛盾，先指出冲突并提出修订，不得自行选择会改变产品目标的方案。技术细节尚待验证时，先做小型原型、查阅对应版本的官方资料并记录结论，不得把猜测写成已确认事实。

## 2. 不可违反的项目约束

- 只在 `zfsn114514/ZF-voice` 新仓库开发。旧仓库 `zfsn114514/ZFSN` 是只读参考源，未经用户明确要求不得修改。
- 不得把新项目合并回旧网站，也不得覆盖、删除或破坏旧网站。
- 不得擅自删减旧版功能、文件格式、用户可见行为或管理能力。若发现旧功能不可迁移，必须说明原因并提出替代方案，等待确认。
- Windows、Android 使用 Flutter；自托管主机控制服务使用 Go；控制平面使用 Cloudflare Workers + D1；实时媒体统一使用 LiveKit SFU。
- 当前版本不引入 TURN，不使用 Cloudflare Worker、KV 或 Tunnel 中转实时媒体或 5 GB 附件正文。
- 单个聊天附件上限固定为 **5,000,000,000 字节**。不得把整个文件读入内存；必须采用流式分块上传、续传、校验和 Range 下载。
- 不得将旧版临时聊天消息缓冲区描述为永久聊天历史。聊天历史的持久化、保留和删除策略必须明确实现。
- 所有服务器和频道权限必须由服务端校验；不得信任客户端传来的角色、服务器 ID 或隐藏按钮。
- 不得提交真实密钥、OAuth Secret、签名私钥、生产 Token 或个人数据。日志、测试快照和错误消息必须脱敏。
- 不得为了让 CI 通过而删除有效测试、跳过关键安全检查或伪造测试结果。
- 未经用户批准，不得擅自改变已确认的技术选型、产品范围、网络限制或数据保留承诺。

## 3. 每次接手任务的工作流程

1. 阅读本文件及与任务相关的规格、架构、审计文档。
2. 检查当前分支、工作区状态、相关源文件、已有测试和最近 CI；先确认任务是否已经部分实现。
3. 识别依赖项、影响范围、安全边界和平台差异。
4. 将工作拆成可独立验证的小步骤；优先修复基础设施和协议契约，再实现依赖它们的 UI。
5. 编写或更新测试，再实现功能；安全敏感逻辑必须覆盖拒绝路径、异常路径和权限边界。
6. 执行适用的格式化、静态检查、单元测试、集成测试和目标平台构建。不能运行的测试要明确写出原因。
7. 更新相关文档、任务状态和迁移审计记录。
8. 提交代码时使用清晰、单一目的的提交说明；不要把无关重构混入功能提交。
9. 最终报告必须区分：**已实现、已测试通过、仅编译通过、尚未测试、仍未实现**。附上测试命令和结果；不得把 CI 排队或未完成写成通过。

## 4. 任务状态标记

任务状态只能按证据更新：

- `[ ]` 尚未完成。
- `[~]` 正在进行，或部分实现但验收未完成。
- `[x]` 实现完成且对应验收测试通过。
- `[!]` 被外部依赖、平台限制或待用户决策阻塞。

仅有代码文件或 UI 控件，不足以标记为 `[x]`。跨平台功能必须分别记录 Windows、Android、Web 的实现和验证状态。真实网络、真实设备、Windows 安装/升级等人工验收不得用单元测试替代。

## 5. 任务清单与开发顺序

任务按依赖顺序组织。可并行开发互不依赖的模块，但必须先冻结共享 API、数据模型和权限契约。

### 阶段 A：工程基线与主机安全边界

- [x] **A-01 本机管理接口认证与 IPC**
  - 目标：为 Flutter 管理界面提供安全的本机控制通道。
  - 涉及模块：`server/internal/httpapi/`、`server/internal/host/`、新增 IPC 模块、Windows ACL/服务身份相关代码。
  - 要求：评估 Windows Named Pipe 与严格 ACL；管理操作只允许授权的本机客户端调用；定义请求身份、授权、重放防护、超时和版本协商。不能只依赖 loopback HTTP 或普通用户可读的静态 Bearer Token。
  - 步骤：梳理现有路由 → 定义威胁模型和 IPC 契约 → 实现 Windows IPC 与非 Windows 开发替代方案 → 将管理操作迁移到受保护通道 → 限制 HTTP API 为必要的只读健康检查。
  - 验收：未授权进程不能执行管理操作；越权、畸形、过期和重放请求被拒绝；服务停止/重启时 IPC 正确清理；Windows 原生 CI 与安全测试通过。
  - 依赖：现有 Go Host、Windows Service、DPAPI/ACL 基础。
  - 验收证据：功能与修复提交 `5fd38fe`、`1a739e6`；GitHub Actions [#98（run 51737465716）](https://github.com/zfsn114514/ZF-voice/actions/runs/51737465716) 三个任务全部通过（Ubuntu `go test -race -count=1 ./...`、`go vet`、gofmt；`windows-latest` 原生 `go test -count=1 ./...` 与 `go vet`；Ubuntu 交叉编译 Windows AMD64）。设计见 [ADR-0001](architecture/decisions/0001-local-management-ipc.md)。
  - 边界说明：本项标记的是 Go 本机 IPC 与管理通道安全验收完成；具体业务管理动作迁移（LiveKit 状态/控制等）属 A-02 等后续任务；Flutter 非提权 UI 的提权交互/受限 broker 与真实 Windows 安装部署验收仍未实现（详见 ADR-0001）。

- [x] **A-02 LiveKit 与主机状态 API**
  - 目标：让管理 UI 获得真实的 Go 服务和 LiveKit 状态。
  - 涉及模块：`server/internal/hoststatus/`、`server/internal/mgmtapi/`、`server/internal/hostruntime/`、`server/internal/livekit/`、`server/internal/host/`、`server/cmd/zfvoice-server/`。
  - 要求：区分管理 API 存活、LiveKit 进程运行、LiveKit 健康就绪、服务器已注册和公网可达；不得把其中一个状态冒充全部状态。
  - 实现：新增受保护 IPC 动作 `host.status`（五维快照）与 `livekit.status`（进程+健康子树），均要求管理员权限且不接受业务参数；HTTP 仍只提供只读 `/healthz`、`/readyz`（所有状态路径返回 404）。`hostruntime` 通过 `runWithSupervisor` 将管理 API 与 LiveKit 监管故障解耦；`StatusTracker` 维护进程状态机与周期健康探测；可选 `ZFVOICE_PUBLIC_URL` 经 SSRF 安全校验与 15s 单飞缓存探测公网可达。CLI 支持 `status` 与 `status -livekit`。设计见 [ADR-0002](architecture/decisions/0002-host-livekit-status-api.md)。
  - 验收：状态转换、启动失败、崩溃与重启预算、周期健康探测超时、管理 API 与 LiveKit 故障解耦、IPC 越权/参数/超时、HTTP 404、SSRF 拦截、IP 固定拨号、不跟随重定向、CLI 输出均有自动化测试。
  - 验收证据：本地 Go 1.23.12 Windows AMD64 `go test -count=1 -skip '^TestWindowsPipeDACLEndpointSecurity$' ./...`、`go test -count=3`（新增包）、`go vet ./...`、`gofmt -l .`、Windows AMD64 `go build` 全部通过；完整测试在提交时的本机环境中仅 `TestWindowsPipeDACLEndpointSecurity` 失败，原因是本机第三方安全策略向命名管道额外注入了 `S-1-5-1000-...` ACE（在基线提交 `a0352c1` 上同样失败，清洁 Windows CI 未受影响）。本机缺少 CGO 编译器，`go test -race` 需由 Ubuntu CI 验证；GitHub Actions 对本轮提交的运行结果以实际页面为准。
  - 边界说明：本项标记 Go 主机侧五维状态契约与自动化测试完成；`registration` 仍如实报告 `unconfigured`（真实注册属 B-03/C-01），公网 HTTPS/TCP 探测不能证明 UDP 媒体可达；Flutter 管理界面状态面板、非提权 UI 提权交互与真实 Windows 主机安装联调仍未实现（见 A-03）。

- [~] **A-03 Windows 服务与 LiveKit 运行基础**
  - 目标：形成可靠的 Windows 常驻主机基础。
  - 当前已有：Go Windows Service 基础、可配置且有上限的 SCM 恢复策略与 Windows 应用事件日志（脱敏、非 Windows 降级）、有序停机策略（40 秒预算、不掩盖失败）、防火墙最小权限审计清单（仅审计，不实际修改系统防火墙）、LiveKit v1.14.1 固定资产 SHA-256 校验安装器、DPAPI 凭据存储、受保护目录 ACL、LiveKit 子进程监管与周期健康探测。详见 [ADR-0005](architecture/decisions/0005-windows-service-runtime.md)。
  - 剩余：真实 Windows 主机验收（安装/重启/异常退出恢复/停止/卸载、事件日志实写、SCM 恢复真机行为、40 秒预算与 45 秒 WaitHint 配合）、安装/卸载图形化流程与 UAC 提权交互、防火墙规则实际应用与回滚、升级回滚、首次下载失败体验、LiveKit 应用层优雅关闭。
  - 验收：在干净 Windows 环境安装、重启、异常退出恢复、停止、卸载；验证密钥 ACL、端口规则和数据保留。
  - 本地验证：Go 1.23.12 Windows AMD64 `go test -count=1 -skip '^TestWindowsPipeDACLEndpointSecurity$' ./...`（11 包）、`go vet ./...`、`gofmt -l .`、Windows AMD64 `go build` 通过；真实主机与 CI 结果以实际环境为准。

### 阶段 B：协议、数据模型与控制平面

- [x] **B-01 定义跨平台 API 契约**
  - 目标：冻结 Windows、Android、Web、Go Host 和 Worker 共用的数据结构。
  - 涉及模块：`docs/API_CONTRACT.md`、`docs/contracts/`、`docs/architecture/decisions/0003-api-contract.md`。
  - 实现：v1 冻结 UUIDv7、camelCase JSON ↔ snake_case DB（ADR-0001/0002 既有 snake_case 例外保留）、RFC3339 UTC、统一错误格式与 23 个错误码、cursor 分页、幂等键、Bearer 鉴权头与鉴权级别、限流头与 `Retry-After`、版本协商与兼容策略；覆盖账户/会话、OAuth 关联、服务器注册/发现/心跳、频道与成员/角色、LiveKit 短期 Token、聊天与 5 GB 附件上传会话、直播目录、资料同步共 65 个操作，并逐字段核对 ADR-0001/0002 已冻结的五维状态。机器可读契约含 OpenAPI 3.1、25 个 JSON Schema 与 60 份示例。
  - 验收：`node --test docs/contracts` 8/8 通过（Schema 与 `$ref` 可解析、示例校验、错误码集合一致、路径方法唯一、分页/版本/幂等头规则、五维状态逐字段比对 Go tag、5 GB 上限与字段映射约定）。
  - 边界说明：本项仅冻结协议契约与契约测试；除 2 个 Host 健康检查外其余 63 个端点均未实现，真实 HTTP/WSS 联调待 B-03 及后续任务。

- [x] **B-02 D1 数据模型与迁移**
  - 目标：设计账户、身份、Session、服务器、频道、成员、权限、直播目录和附件元数据的数据模型。
  - 涉及模块：`control-plane/migrations/`（`0001_init.sql`、`0002_channel_description.sql`、`0003_api_contract_alignment.sql`、`test_migrations.py`）、`docs/DATA_MODEL.md`、[ADR-0004](architecture/decisions/0004-d1-data-model.md)。
  - 实现：三类数据归属（D1 仅存目录/元数据、主机本地存配置与受保护凭据、附件正文存服主数据卷）；复合外键 `(server_id, channel_id)` 在数据层拒绝跨服务器 ID 替换；`oauth_identities(provider, provider_subject)` 唯一防重复账户、一账户一服务器、每服务器唯一服主；显式保留期（旧版 100 条内存缓冲区不迁移为历史）；`0003` 按冻结契约 v1 收敛 C2–C12（`v_server_directory` 派生状态、`public_endpoint`≠`livekit_url`、一次性注册/可轮换主机令牌、`max_members`/`totalBytes` 可空、服务器级审核字段、guest 消息幂等、上传/直播契约枚举、申请/举报表、3 位小数秒写入）。
  - 验收：`python -m unittest discover -s control-plane/migrations -v` 30/30 通过（重复身份、并发注册冲突、一账户一服、跨服务器越权、事务部分失败回滚、删除级联与审计存活、5 GB 边界与 0 字节、分块续传状态机、心跳过期恢复、幂等键、受控表重建数据保留）。
  - 边界说明：仅在 Python 3.13 内置 `sqlite3` 内存库验证；Cloudflare D1 远端 `apply`、Worker 集成与真实 5 GB 传输尚未验证（B-03/E-02）。

- [x] **B-03 Cloudflare Worker 控制平面**
  - 目标：实现账户 API、OAuth 回调、服务器注册/发现、心跳、频道元数据、权限检查、短期 LiveKit Token 和直播目录元数据。
  - 涉及模块：`control-plane/worker/`（`src/{app,router,index}.js`、`src/http/`、`src/auth/`、`src/db/`、`src/middleware/`、`src/audit.js`、`src/routes/*.js`、`test/*.test.js`）、`control-plane/migrations/0004_account_profile_fields.sql`。
  - 实现：零依赖 Cloudflare Worker 控制平面，含统一错误信封/23 错误码、UUIDv7、协议版本协商、限流头、`Idempotency-Key` 重放与冲突、Session 与服务器级角色鉴权、Host/Enrollment Token（仅哈希）、LiveKit HS256 短期 Token（默认 600s 上限 900s）、审计日志。已实现全部 51 个控制平面端点：账户/会话/资料（12）、服务器注册/发现/心跳/成员/角色/封禁/禁言（15）、频道/加入/成员/白名单（9）与 LiveKit Token（1）、聊天消息（3）、上传授权与附件元数据（2）、直播目录/申请/审批/心跳/结束/viewer-token/举报（9）。`/v1/host/*` 数据平面端点按契约由服主 Go 主机提供，Worker 明确返回 404。
  - 验收：`node --test`（`control-plane/worker`）124+ 项通过，覆盖认证/授权矩阵、跨服务器 ID 越权拒绝、输入校验、限流 429、幂等重放/冲突、分页游标、心跳过期/恢复、LiveKit JWT 签名校验、响应字段集合与脱敏断言；`python -m unittest discover -s control-plane/migrations` 30/30 通过。
  - 边界说明：未在真实 Cloudflare Workers/D1 部署或使用 `wrangler` 验证；限流默认为每 isolate 内存实现（非全局精确）；访客受限凭据签发在已冻结契约与 schema 中无定义，`authenticated-or-guest` 端点本轮要求有效 Session，属已记录缺口；OAuth 五个端点属 B-04。

- [~] **B-04 OAuth 与账户兼容迁移**
  - 目标：支持 Google、GitHub、Steam 登录，兼容旧账户和身份关联。
  - 要求：审计旧账户字段和会话行为；设计 PKCE/state/nonce、回调校验、账户关联确认、冲突处理、Session 撤销和恢复流程。
  - 验收：首次登录、重复登录、身份冲突、解绑、封禁、账户删除、回调重放和会话撤销均有测试；不得静默创建重复账户。
  - 已实现（OAuth 端点）：迁移 `control-plane/migrations/0005_oauth_states.sql`（`oauth_authorization_states` 仅存 `state_hash`、PKCE `code_verifier`、nonce；`oauth_link_requests`；`oauth_idempotency_keys`）；`control-plane/worker/src/auth/oauth.js`（PKCE S256、state/nonce、脱敏资料、Google/GitHub/Steam 真实 HTTPS 适配器，可注入 fetch）；`src/routes/oauth.js` 注册 5 个契约端点（start/callback/identities/link/unlink），接入 `src/routes/index.js`。同一 `(provider, provider_subject)` 只归属一个账户，新身份不静默合并；链接确认走一次性 `linkToken`（仅存哈希）；停用/删除账户拒绝登录；`oauth_authorization_states` 一次性消费防回调重放；provider 凭据只从 `ctx.env` 读取，缺失返回 503，错误与审计脱敏。
  - 已实现（旧账户兼容迁移）：`control-plane/tools/legacy-account-migration.mjs`（零第三方依赖，`--legacy/--target/--dry-run/--report`，单事务执行失败整体回滚，校验目标库已应用迁移 1..5 并启用外键；确定性 UUIDv7；旧 `password_rec` PBKDF2-HMAC-SHA512 转为 `pbkdf2-sha512$<iter>$<saltHex>$<hashHex>`，iter>100000/缺失/非法记录置 NULL 并计入 `requiresPasswordReset`；guest 跳过；身份/会话冲突计入 issue 且报告与错误严格脱敏，不输出盐/hash/token）。`accounts.js` 增加旧哈希严格校验与登录成功后的条件更新（CAS）透明升级为 `pbkdf2-sha256`，升级失败仅记录脱敏日志且不影响登录，幂等重放不触发升级。
  - 已实现（OAuth 断言加固）：`control-plane/worker/src/auth/oidc.js` 用 WebCrypto 对 Google `id_token` 做本地 RS256 验签（JWKS 带 TTL 缓存、未知 `kid` 最多强制刷新一次、`alg` 必须恰为 `RS256`、拒绝无签名/nonce、`iss`/`aud`/`azp`/`exp`/`iat`/`nbf`/`sub` 声明校验，失败即 `invalid_grant`/`service_unavailable` 且不创建账户、身份与会话）；`src/auth/oauth.js` 中 Google 适配器要求 token 端点必须返回 `id_token`，并要求 userinfo `sub` 与已验签 claims 的 `sub` 一致。Steam 适配器改为 fail closed：只接受经 Steam `check_authentication` 返回 `is_valid:true` 的完整 OpenID 断言，并额外校验 `claimed_id`/`identity` 为同一 SteamID64 URL、`return_to`/`realm`/`op_endpoint` 与期望值一致、安全相关字段必须在 `openid.signed` 内；仅格式合法的 `claimed_id` 一律拒绝。回调把一次性 `state` 传给适配器用于绑定 `openid.return_to`。
  - 验证：`node --test`（`control-plane/worker`）184/184 通过（含 `test/oidc.test.js` 9 项本地验签矩阵与 `test/oauth.test.js` 26 项，其中 Google/Steam 适配器用例改为离线 RSA 签名与 mock fetch；`test/legacy-migration.test.js` 17 项与 `test/maintenance.test.js` 4 项保持通过）；`python -m unittest discover -s control-plane/migrations` 30/30 通过（未新增迁移）；`node --test docs/contracts` 8/8。
  - 剩余：真实 Google/Steam 账号、真实 Cloudflare Workers/D1 部署与真实验签联调仍未验证；**Steam 登录当前在冻结契约下不可用**——`OAuthCallbackRequest.code` 上限 512 字符（`docs/contracts/schemas/requests.json`）无法承载完整 OpenID 断言，路由在进入适配器前即以 `validation_error` 拒绝，适配器的完整断言校验路径仅由离线单测覆盖；需契约放宽或服务端中转断言后才能启用。旧账户迁移脚本未在真实 D1 或生产旧库演练。
  - 已知设计取舍：state 重放/过期/provider/PKCE 失败按契约可用错误码映射为 `409 conflict`/`400 bad_request`（契约未单列 `replay_rejected`）；解绑唯一登录方式返回 `conflict`（`oauth.yaml` 未列但 `API_CONTRACT.md §2.2` 要求）。

### 阶段 C：服务器、频道和权限

- [~] **C-01 服务器注册与服主管理**
  - 目标：实现一个账户最多拥有一个服务器、主机注册、心跳和离线/恢复状态。
  - 验收：服务器只能由所有者管理；伪造主机身份、重复注册、过期心跳和服务器转移均有测试。
  - 已实现（控制平面 + 主机侧注册）：Worker `servers.js` 覆盖服务器创建/查询/更新、一次性注册令牌、主机注册与心跳（成功心跳在同一 `db.batch` 中滑动续期活跃主机令牌 `expires_at = now + 1h`）、服务器成员/角色/封禁/禁言与服务器归属约束；主机侧新增 `server/internal/controlplane`（仅 HTTPS 的注册/心跳客户端，不跟随重定向，回环 HTTP 仅显式允许；`Manager` 状态机 `unconfigured/registering/registered/failed`，凭据优先级 显式配置 → `CredentialStore` → 一次性 `EnrollmentToken`，心跳 5..300s、失败 0.5..60s 指数退避并遵守 `Retry-After`，401/403/404/409/410 立即停止，日志/状态脱敏），`hostruntime` 已将其接入服务生命周期并把真实状态写入 `host.status` 的 `registration` 维度（未配置保持 `unconfigured`，配置无效为 `failed`）；DPAPI 命名密文 `host-credentials` 持久化注册结果（Windows 服务模式）。设计见 [ADR-0007](architecture/decisions/0007-host-controlplane-registration.md)。
  - 已实现（服务器归属查询「我的服务器」）：`GET /v1/servers/mine`（Bearer Session，限流桶 `servers.mine` 120/账号）返回调用者 `server_memberships.status='active'` 且 `servers.status='active'` 的服务器，**忽略** `discovery_visible` 与心跳，离线/过期心跳/隐藏服务器同样返回；`status` 仍为真实 online/offline，owner 在前、其余按加入时间倒序，响应 `{items:[{server,role}],nextCursor:null,hasMore:false}`。`GET /v1/servers/:serverId` 同步放宽：有效 Session 且为该服务器 active 未封禁成员时，即使 `discovery_visible=0` 或心跳离线也返回完整 Server，未认证/非成员仍 404（不泄露存在性）。契约已同步到 `docs/API_CONTRACT.md`、`docs/contracts/openapi.yaml`、`paths/servers.yaml`、`schemas/server.json`、`examples/myServers.example.json`；`servers.test.js` 覆盖 401、隐藏/离线可见、非成员 404、公开匿名 200、未知 ID 404。
  - 验证：`go test -count=1 ./internal/controlplane`（49 项）、`./internal/hostruntime`、`./internal/config`、`./internal/secretstore` 通过；Worker `servers.test.js` 覆盖重复注册、过期心跳、心跳滑动续期与离线超时。
  - 剩余：真实 Cloudflare Workers/D1 环境下的端到端注册/心跳/过期/恢复联调；主机在令牌过期后自动重新注册/轮换（当前需服主 `rotate-host-token` 并重新配置，心跳被拒后转 `failed`）；服务器转移流程与管理 API/UI；平台运维与服主管理界面、真实主机状态展示。

- [~] **C-02 频道与成员系统**
  - 目标：实现频道创建/编辑/删除、公开/私密、可选密码、白名单、成员列表和访客加入。
  - 验收：跨服务器 ID 替换不能越权；访客仅能执行明确允许的操作。
  - 已实现（控制平面）：`control-plane/worker/src/routes/channels.js` 提供 9 个契约端点（频道列表/创建/详情/编辑/删除、加入、成员列表、白名单），含公开/私密/白名单/可选密码校验、服务器角色、跨服务器复合 ID 防越权、cursor 分页与审计；`channels.test.js` 覆盖角色矩阵、跨服务器 ID 替换拒绝、私密/白名单访问控制与输入校验。
  - 剩余：访客受限凭据（契约与 schema 未定义，当前 `join` 要求有效 Session，属已记录缺口）、频道排序/历史配置迁移、Flutter/Web 频道与成员 UI、Go 主机侧频道元数据/权限缓存同步。

- [~] **C-03 管理与审核能力**
  - 目标：迁移旧管理功能中仍适用的用户、频道、封禁、禁言、踢出和审计能力，并建立服务器级管理 UI。
  - 要求：平台运维权限与服务器服主/管理员/成员角色分离。
  - 验收：所有管理动作在服务端鉴权并写入可追溯审计记录；覆盖越权、角色降级和封禁后连接撤销。
  - 已实现（控制平面）：服务器成员角色管理/踢出、服务器级封禁/禁言（带永久哨兵值）、频道编辑/删除与白名单、审计日志写入（脱敏）、平台 `operator` 与服务器 `owner/admin/member` 分离已由 Worker `servers.js`/`channels.js`/`audit.js` 实现并由 `servers.test.js`/`channels.test.js`/`auth.test.js` 覆盖；旧全局邀请码/验证码/平台运维面板与审计查询 API、Flutter 管理 UI 尚未实现。
  - 已实现（媒体层即时撤销）：新增 `control-plane/worker/src/livekit_admin.js`——按房间签发 60s HS256 admin 令牌（`video:{roomAdmin:true, room:<room>, roomJoin:true}`），房间名由该服务器 `status='active'` 频道经 `liveKitRoomName` 生成（**不调用需要更宽授权的 `ListRooms`**，本机实例对该 RPC 返回 401），逐房间调用 Twirp `RemoveParticipant`（踢出/封禁）与 `UpdateParticipant`（禁言 `canPublish:false`、解除禁言 `canPublish:true`）。单请求 5s 超时、fetch 可注入、404（房间/参与者已不在）良性忽略、单房间失败隔离，整体 best-effort：任何失败都不改变控制平面状态码与响应体形状，结果写入审计 `mediaRevocation=applied|skipped|failed` + `mediaRevocationReason`（不记录 token/密钥/上游原文）。真实实例已用只读诊断确认 per-room admin RPC 鉴权通过（指定房间返回 `404 participant does not exist`），密钥与 `D:\ZFSNwebsite\tools\livekit\livekit.yaml` 一致；尚未做真实参与者断开端到端验证。
  - 剩余：真实端到端验证踢出/封禁/禁言后媒体确实断开（需两个真实参与者）；已归档频道内参与者不在撤销范围；角色降级（admin→member）不触发媒体撤销；旧邀请码/验证码与审计列表迁移、平台运维接口、服务器级管理 UI 与真实主机联调。

### 阶段 D：LiveKit 实时媒体与音频

- [~] **D-01 LiveKit 客户端连接**
  - 目标：Windows、Android、Web 使用统一房间标识和短期 Token 接入每个服主的 LiveKit SFU。
  - 要求：统一信令与 Token 权限语义；UDP 优先、ICE/STUN、可用时 TCP 回退；当前版本不使用 TURN。
  - 验收：三平台互通；连接失败能区分发现、鉴权、TLS、信令和媒体连通性问题；记录 NAT/CGNAT 限制。
  - 已实现（Flutter 客户端连接层）：新增 `livekit_client 2.3.3`（仍兼容 Flutter 3.24/Dart 3.5 的最高版本；2.4.0 起依赖 `collection ^1.19.1` 与 Flutter 3.24 固定的 1.18.0 冲突）。`client/lib/features/voice/` 提供与 SDK 解耦的领域模型、`VoiceRoomGateway` 抽象与 `LiveKitVoiceGateway` 适配器：房间事件归约为连接/加入/离开/更新/说话人/阶段/断开七类事件，只映射音频轨道静音，重连后以服务端快照覆盖本地成员列表。`VoiceRoomController` 按“加入许可 → 短期 Token → 媒体连接”顺序执行，Token 与房间名均以控制平面响应为准，连接整体 25 秒超时。失败分类见 `voice_failure_mapping.dart`：`authorization`（401/403、NotAllowed）、`timeout`、`signaling`（InternalError/5xx）、`media`（`MediaConnectException`/`NegotiationError`/轨道发布失败）、`tls`（握手/证书文本）、`discovery`（DNS/套接字/地址非法）、`token`（控制平面加入或许可签发失败）与 `internal`；展示文案统一 `redactSensitive` 并截断 160 字符，不输出 Token。
  - 已实现（验证）：`flutter analyze` 无问题；`flutter test` 208 项全部通过，其中语音相关 37 项（失败分类/脱敏 7、控制器 21、面板 5、设置持久化 4）；`flutter build apk --debug` 已用 JDK 17 真实构建成功（约 126 MB，含 WebRTC 原生库，详见 G-01）。原生 WebRTC 固定 `flutter_webrtc 0.12.5+hotfix.2`（直接依赖仅用于锁定传递版本：0.12.6 起使用 Flutter 3.27+ 的 `TextureRegistry.SurfaceProducer`，在 Flutter 3.24.5 上编译失败）。ICE 服务器由 LiveKit 服务端在 JoinResponse 下发（客户端不覆盖 `RTCConfiguration`，v1 仅 STUN），语音代码本身不直接调用 WebRTC API。
  - 剩余：真实 LiveKit v1.14.1 主机端到端联调（真实 Token、UDP/TCP 回退、弱网/断网重连）；Windows 与 Android 真机互通；Token 到期后的重连换票策略；Web 客户端接入；真实 NAT/CGNAT 环境记录。当前无 TURN，受限网络可能无法建立媒体连接。

- [~] **D-02 音频设备与处理**
  - 目标：迁移麦克风/扬声器选择、输入音量、降噪、回声消除、自动增益、VAD、PTT、发言指示、加入/离开提示音和成员独立音量。
  - 要求：逐平台核验真实音频能力；不允许只做 UI 假控件。
  - 验收：Windows、Android、Web 分别有设备切换、蓝牙/路由、后台行为和音频处理测试记录。
  - 已实现（设备与处理最小闭环）：进入房间后自动枚举 `Hardware.audioInputs()`/`audioOutputs()`，面板“音频设置”可切换麦克风；桌面端支持切换扬声器，移动端明确提示“当前平台不支持切换扬声器”。降噪、回声消除、自动增益、90 Hz 高通滤波通过 `AudioCaptureOptions` 真实下发：已发布麦克风用 `LocalAudioTrack.restartTrack` 重启采集使设置生效，麦克风关闭时只记录、下次开启时重启轨道；设备热插拔经 `Hardware.onDeviceChange` 触发重新枚举，失效选择自动清理。
  - 已实现（PTT 与本地设置）：音频设置区提供 PTT 开关、快捷键绑定（默认 F8，可重新捕获，修饰键拒绝）与按住说话；全局键盘处理器仅在频道页前台、无输入框焦点且无弹窗时消费按键，输入框聚焦或弹窗期间松开也会强制结束 PTT，避免麦克风常开；手动开启的麦克风不会被 PTT 松开误关。设备、处理开关、PTT 绑定与开关通过 `path_provider` 写入应用支持目录 `voice_settings.json`，进房后自动恢复并下发；设置只在本地保存，不进入控制平面契约。
  - 已实现（成员音量与提示音）：远端成员音量通过 `flutter_webrtc` 的 `Helper.setVolume` 直接作用于订阅音频轨道，支持 0–200%，按成员 identity 持久化；成员重新订阅/重新发布时网关继续应用已保存音量。加入/离开提示音使用 `audioplayers` 播放打包 WAV（本机播放，不进入语音轨道），首次连接快照与重连恢复只建立基线不误播；提示音开关与成员音量写入 `voice_settings.json`。
  - 已实现（验证）：`flutter analyze` 无问题；当时 `flutter test` 252 项全部通过（后续基线增至 258 项），其中语音相关 56 项（失败分类/脱敏 7、设置持久化 5、提示音归约 5、控制器 32、面板 7）；`flutter build apk --debug` 成功（约 126 MB，含 `audioplayers` 原生插件）。
  - 剩余：输入音量（`livekit_client 2.3.3` 的 `LocalAudioTrack` 无采集增益接口）、VAD、音频焦点与蓝牙/后台行为；Windows/Android/Web 真机设备、蓝牙路由、PTT 实际手感、提示音音量与音质测试尚未执行。

- [~] **D-03 房间状态与实时事件**
  - 目标：实现成员加入/离开、静音状态、发言状态、网络质量、重连和房间事件。
  - 验收：断网重连、重复事件、权限撤销和房间销毁均可恢复且不产生幽灵成员。
  - 已实现：`VoiceRoomController` 归约成员加入/离开、静音/取消静音、活跃说话人、网络质量、重连与断开事件；重复加入事件按 identity 去重，未知 identity 的更新被忽略，避免幽灵成员；重连由 `reconnecting` 阶段表示，重连成功后用服务端快照覆盖列表；意外断开进入 `failed` 并可重试，主动离开不会误报失败。
  - 已实现（数据通道聊天刷新）：语音房间内发送聊天成功后，通过 LiveKit 可靠数据通道广播 `chat.updated`（topic `zfvoice.chat`，只含频道与消息 ID）；接收端校验版本、类型和频道后 250 ms 去抖触发 `ChatController.refreshLatest()`，静默拉取最新一页并按 messageId 去重合并，不改变已有分页游标；数据通道负载不被当作消息正文，伪造广播最多造成一次 REST 刷新。
  - 已实现（重连聊天补拉）：语音连接从 `reconnecting` 恢复为 `connected` 时，控制器主动发出一次聊天刷新信号，补拉断线期间可能错过的数据通道提醒；仅恢复时触发，重复的 connected 事件不会重复补拉。
  - 剩余：真实断网/丢包/权限撤销（封禁、禁言、角色降级后的连接撤销）联调；房间销毁与重连退避次数展示；数据通道聊天刷新与重连补拉尚未在真实 LiveKit 主机上验证。上述“幽灵成员/重复事件”目前由假网关的事件序列测试覆盖，真实服务端行为待端到端验证。

### 阶段 E：聊天、历史和 5 GB 附件

- [~] **E-01 聊天消息服务**
  - 目标：实现实时文字聊天，并明确是否提供持久化历史、保留期限、分页、导出和删除。
  - 要求：旧版最多保留最近 100 条内存消息，不等于永久历史；新项目必须显式决定并实现持久化策略。
  - 验收：消息顺序、重复提交、重连补拉、权限撤销、保留清理和删除行为有测试。
  - 已实现（控制平面）：`control-plane/worker/src/routes/messages.js` 提供 `GET/POST /v1/channels/{channelId}/messages` 与 `DELETE /v1/channels/{channelId}/messages/{messageId}`，含 500 字符校验、v1 单附件、频道可见性/成员/封禁/私密白名单服务端校验、cursor 分页、`Idempotency-Key`（`messages.idempotency_key_hash` 部分唯一索引）与作者/管理员删除；消息写入 `expires_at = created_at + 90 天`（设计保留期，非永久历史）；`messages.test.js` 覆盖顺序、重复提交、权限撤销与删除。定时维护 `control-plane/worker/src/maintenance.js` + `src/index.js` 的 `scheduled` 入口（`wrangler.toml` 每 10 分钟 cron）按批删除过期消息（保留 `audit_logs`，附件元数据 `message_id` 按外键置 NULL），同时清理过期 Session、幂等键与 OAuth 一次性状态；`test/maintenance.test.js` 覆盖到期/保留边界、批量上限、审计存活、幂等重复运行与脱敏失败日志。
  - 已实现（Flutter）：频道页「导出聊天记录」菜单支持 Markdown / JSON，写入系统文档目录 `ZFVoice/exports` 并在 SnackBar 提示路径；文件头标注导出时间、消息数与 90 天保留期，消息统一按时间正序，已删除消息只留占位；`message_export_test.dart` 覆盖排序/占位/文件名/自动建目录，`chat_export_test.dart` 覆盖导出落盘与空列表提示。
  - 剩余：实时投递（WebSocket/LiveKit data）与重连补拉端到端（Flutter 已在语音房间内接入数据通道信号与重连补拉，真实主机待验证）；导出文件的恢复/导入策略；访客受限凭据（契约未定义，当前要求 Session）；主机侧权威聊天存储；Web 聊天界面；真实 Cloudflare Cron/D1 环境验证。

- [~] **E-02 5 GB 分块上传与续传**
  - 目标：支持单附件最大 5,000,000,000 字节。
  - 涉及模块：`server/internal/filetransfer/`、上传 Session 元数据、Worker 短期授权、后续 HTTP 数据面与 Flutter/Web 上传器。
  - 要求：客户端直接 HTTPS 上传到服主主机；分块、断点续传、并发限制、流式落盘、逐块校验、最终 SHA-256、原子提交；不能经 Worker/Tunnel/KV 中转文件正文。
  - 步骤：定义上传 Session 协议 → 认证并创建 Session → 分块写入临时文件 → 续传状态查询 → 完整性校验 → 原子提交 → 附件元数据关联聊天消息 → 过期清理。
  - 验收：覆盖 0 字节、边界大小、5 GB 上限、超限、重复块、乱序块、断网续传、磁盘满、进程崩溃、摘要不匹配、权限撤销和并发上传；测试证明内存使用不随文件总大小线性增长。
  - 当前进展（引擎层已完成）：`server/internal/filetransfer` 实现可注入根目录/时钟/权限配额回调/MIME 校验器的核心引擎，支持 0..5,000,000,000 字节、分块 1..16 MiB（默认 8 MiB）、块索引 0..596、重复块幂等/冲突、乱序块、重开续传、32 KiB 固定缓冲流式落盘与全文件 SHA-256、原子提交/回滚、配额预留与释放、过期清理、权威文件名/MIME 白名单。设计见 [ADR-0006](architecture/decisions/0006-host-file-transfer.md)。
  - 本地验证：`gofmt -l internal/filetransfer` 为空；`go vet ./internal/filetransfer` 通过；`go test -count=1 ./internal/filetransfer` 通过（约 5 s）；全量 `go test -count=1 -skip '^TestWindowsPipeDACLEndpointSecurity$' ./...` 12 包通过。
  - 已实现（HTTP 数据面）：`server/internal/hostdata` 提供 5 个契约端点（创建上传会话、查询会话、写入分块、完成、中止），`server/internal/host` 在配置 `ZFVOICE_DATA_LISTEN_ADDR` 时启动独立 HTTPS（TLS 1.2+）`/v1/host/*` 监听；校验 Worker HMAC-SHA256 upload token（typ/serverId/exp/iat/maxBytes/chunkSize，常量时间比较，serverId 不匹配返回 403，缺密钥 503 fail closed）、23 错误码统一信封、`X-Protocol-Version`/`X-Request-Id`/`Cache-Control: no-store`、405 `Allow`、JSON 未知字段拒绝、创建/完成幂等缓存与分块流式写入；健康监听仍仅回环且不暴露任何数据面路由。
  - 已实现（二进制签名校验）：`filetransfer.DefaultContentValidator`（`Config.Content` 可注入）对 JPEG/PNG/WebP/GIF/PDF/ZIP/OOXML（ZIP 本地文件头）/旧版 Office（OLE 复合文档）/MP3/MP4 校验魔数前缀，`text/plain` 仅按 MIME 与扩展名接受；写入块 0 时立即以 `unsupported_media_type`（HTTP 415）拒绝并保持会话进度不变，完成时再次校验（含 0 字节二进制上传拒绝与重启后的旧会话）；错误消息不包含文件字节。
  - 已实现（上传/下载带宽限制）：`server/internal/bandwidth` 提供并发安全令牌桶（初始突发 = 每秒速率，上限 64 MiB；超桶容量分段等待；支持上下文取消）与 32 KiB 粒度限速 `Reader`；`hostdata.Config.UploadBytesPerSecond`/`DownloadBytesPerSecond` 按方向共享令牌桶节流分块 PUT 请求体与附件 GET 响应体（背压而非 429，取消即停，上传取消不改变会话进度）；`ZFVOICE_DATA_UPLOAD_BPS`/`ZFVOICE_DATA_DOWNLOAD_BPS` 经 `config.Load` 解析并拒绝非法/负值，主机启动时传入 handler。测试覆盖令牌桶语义、精确等待时长、跨请求共享、上传/下载独立、取消行为与配置解析。
  - 已实现（Flutter 接入层）：`client/lib/features/control_plane/host_data_client.dart` 与 `attachment_transfer.dart` 提供 7 个数据面端点的契约客户端与分块上传器（本地 SHA-256、8 MiB 默认分块、进度回调、续传跳过已收块、网络/408/429/5xx 有限重试、会话状态与分块数上限本地校验），单元测试覆盖上传/续传/重试/错误映射；尚未接入 UI，也未使用真实 TLS 数据面联调。
  - 已实现（请求级速率限制）：`server/internal/ratelimit` 提供可注入时钟、窗口与上限的固定窗口内存计数桶（键空间有界 10000、满时按插入顺序淘汰最旧、多键原子计数、并发不超额）；`hostdata` 上传方向（创建/查询/写块/完成/中止）与下载/删除方向各有服务器/频道/用户三个独立桶，任一超限返回 `429 rate_limited` + 整数秒 `Retry-After`（≥1），且在读取请求体、写幂等缓存、推进会话或进入带宽等待前拒绝；所有数据面响应（含错误/405/未认证/未启用维度）带 `X-RateLimit-Limit/Remaining/Reset`，未经过限流桶的响应返回 `0/0/0` 哨兵且不消耗额度；`ZFVOICE_DATA_{UPLOAD,DOWNLOAD}_{SERVER,CHANNEL,USER}_REQUESTS_PER_MINUTE` 六个变量经 `config.Load` 解析（非法/负值或仅设限流无数据面均启动失败；数据面启用且未设置时默认上传 6000/2400/1200、下载 3000/1200/600；显式 `0` 关闭维度）。计数为进程内状态，不跨重启/多实例共享；未跑 `-race`、未做真实网络压测。详见 ADR-0006 §9。
  - 已实现（启动存储对账）：`filetransfer.Engine.Reconcile` 遍历数据卷删除无 `session.json` 的残留上传目录、`.part`/`assemble.tmp`/`*.tmp`/未记录分块与终态会话临时文件（保留活跃会话已记录且大小一致的分块）；删除无元数据的孤儿对象与已标记删除的残留对象；对元数据存在但对象缺失的附件写删除墓碑并释放配额（`deleted`）；删除未被任何已完成会话引用的活附件（元数据+对象）并释放配额（`reconciled`）；分块缺失/大小不符的会话、对象与元数据大小不一致的活附件仅记入报告不自动修改；`objects/` 中非 UUID 等未知条目保守忽略。`host.Run` 在绑定任何监听前执行一次（单条失败记录告警不掩盖、幂等、一致存储返回空报告），只作用于本机数据卷。测试覆盖各类残留清理、会话仍可续传完成、墓碑与配额释放、孤儿附件清理、不一致只报告、未知条目保留、取消与二次幂等，以及主机启动前对账接线。
  - 已实现（下载/删除令牌与主机校验）：`control-plane/worker` 的 `GET /v1/attachments/{attachmentId}` 在重新校验会话/成员/频道访问后，用共享 `UPLOAD_TOKEN_SECRET` 签发 300 秒 TTL 的 `zfvoice-download-v1` 令牌（HMAC-SHA256，绑定 `attachmentId/serverId/channelId/uploaderId/userId/iat/exp/jti`，其中 `userId` 为请求者）并附加到 `Attachment.downloadUrl` 的 `download_token` 查询参数；当请求者是附件上传者或服务器 `owner`/`admin` 时，同一响应另以 `X-Attachment-Delete-Token` 响应头返回 `zfvoice-delete-v1` 删除令牌（独立 `jti`，不进 `downloadUrl`，普通成员不获得）；缺少密钥返回 503 fail closed。`server/internal/hostdata` 新增 `DownloadTokenPolicy` 本地常量时间验签（先验 HMAC 再严格解析 JSON、UUIDv7 字段、`exp/iat`、TTL 上限、`serverId` 归属、`attachmentId` 绑定与令牌类型与操作匹配：下载只认 `zfvoice-download-v1`、删除只认 `zfvoice-delete-v1`，类型不匹配 403）：下载支持 `download_token` 查询参数或 `Authorization: Bearer`（两者同时出现 400；查询参数在 DELETE 上返回 400），删除只接受 Bearer 删除令牌；`host.Run` 在未注入自定义 `AttachmentPolicy` 时默认装配该策略。Flutter `AttachmentController.preview` 优先使用下载地址中的 `download_token`，缺失时回退会话令牌；`AttachmentController.delete` 读取元数据响应头 `X-Attachment-Delete-Token` 后经 `HostDataClient.deleteAttachment` 直连主机删除（无令牌/畸形头本地 403 且不访问主机，成功后清空预览状态），频道页提供「删除附件」入口。详见 ADR-0006 §11。
  - 已实现（幂等响应跨重启持久化）：`hostdata.IdempotencyCache` 以缓存键的 SHA-256 作为内存索引与磁盘文件名（原始键与上传令牌 `jti` 不落盘），`hostdata.Config.IdempotencyDir` 非空时把成功响应以 `0600` JSON 经 `.tmp-*` + `fsync` + 重命名原子写入并在打开时重载（`host.Run` 自动装配 `<ZFVOICE_DATA_ROOT>/idempotency/`，对账忽略该目录）；过期/键哈希不符记录打开即删，损坏/未知字段/超长/未知文件忽略而不阻止启动，超过条数上限按最接近过期淘汰并删文件，写盘失败降级为进程内重放。测试覆盖创建/完成跨处理器与两个真实主机进程重启重放、同键异体冲突、TTL 过期重执行、坏记录容忍、条数淘汰删文件、记录不泄露键材料/权限 `0600`、不可用目录与写盘失败降级。详见 ADR-0006 §12。
  - 剩余：真实 5 GB 与真实网络断点续传端到端验收、Worker 上传授权与客户端上传器真实联调、运行期周期性孤儿对账（当前仅启动时对账，不一致条目需人工处理；运行期已每 10 分钟清理过期上传会话临时分块并释放配额）、多机共享数据卷的跨实例幂等/限流/配额共享。
  - 历史备注（旧版 8 MiB 上限被本任务 5 GB 取代）：见 `MIGRATION_AUDIT.md §10.2/§12`。

- [~] **E-03 附件下载、预览与删除**
  - 目标：支持鉴权下载、HTTP Range、预览、删除、配额统计和清理。
  - 要求：下载每次重新验证服务器、频道和成员可见性；文件名/MIME 处理安全。
  - 验收：Range、多段请求策略、断点下载、越权访问、孤儿元数据/文件清理、配额释放均有测试。
- 当前进展：引擎层 `OpenDownload`（每次重新鉴权、单段 Range、ETag/Content-Disposition 头、`range_not_satisfiable`）、`DeleteAttachment`（鉴权、删除对象与元数据标记、配额释放）、`CleanupExpired` 已实现并有单元测试；HTTP 数据面 `GET/HEAD/DELETE /v1/host/attachments/{id}` 已接入（单段 Range 200/206、416 带 `Content-Range: bytes */size`、HEAD 405）；Worker 附件元数据路由签发 300 秒 `download_token`，并在请求者为上传者或 `owner`/`admin` 时以 `X-Attachment-Delete-Token` 响应头签发 `zfvoice-delete-v1` 删除令牌；主机默认安装 `DownloadTokenPolicy` 本地验签（下载：`download_token` 查询参数或 Bearer，冲突 400，过期 401 `expired`，跨主机/跨附件/类型不匹配 403；删除：仅 Bearer 删除令牌，`download_token` 查询参数 400，跨主机/跨附件/用下载令牌删除 403，成功后 204，再下载/重复删除 404），Flutter `preview` 已使用下载地址中的 `download_token`（缺失回退会话令牌），`delete` 读取 `X-Attachment-Delete-Token` 并调用 `HostDataClient.deleteAttachment(deleteToken: ...)`，频道页有「删除附件」入口。Flutter 完整下载已接入：`AttachmentController.download` 先读取元数据与下载令牌，流式写入系统下载目录（回退应用文档目录，同名追加序号），支持从 `.part` 单段 Range 断点续传、校验 Range 起点、进度回调、下载速率、中途取消（保留 `.part` 供下次继续）与全文件 SHA-256 校验，完整 `.part` 直接校验落盘，校验失败删除临时文件；频道页提供「下载到本地」按钮、进度与取消入口。
  - 剩余：多段 Range 明确策略（当前拒绝）、启动对账已处理孤儿对象/元数据（运行期周期性对账尚未实现）、预览与配额统计 API 联调、真实 5 GB 下载与断点续传端到端验收、真机大文件取消后文件句柄释放与磁盘残留复核。

### 阶段 F：屏幕共享与直播

- [~] **F-01 屏幕/窗口共享**
  - 目标：迁移屏幕/窗口采集、480p 至 4K 画质选项、帧率、码率、内容类型预设和平台支持时的系统音频。
  - 验收：按平台记录权限弹窗、采集源、系统音频和停止/重连行为；不支持的能力明确禁用或说明。
  - 已实现（桌面最小闭环）：`VoiceScreenShareQuality`（480p/720p/1080p/4K，15 fps，1.2–12 Mbps）与 `VoiceScreenShareOptions`；LiveKit 网关用 `localParticipant.setScreenShareEnabled` + `ScreenShareCaptureOptions` 发布屏幕轨道，`TrackSubscribed`/`TrackUnsubscribed` 中按 `screenShareVideo` 转发远端轨道；控制器维护本机共享状态、忙碌态、本地轨道与 `identity → 轨道` 的远端映射，成员离开/离房/失败时清理；画质档位持久化到 `voice_settings.json`，共享中锁定避免中途重启采集；面板「屏幕共享」区提供画质选择、开始/停止、本地与远端预览（`VoiceScreenView` 封装 `VideoTrackRenderer`），非桌面端显示明确禁用说明。验证：`flutter analyze` 无问题、当时 `flutter test` 252 项通过（语音相关 56，其中控制器 32、面板 7；后续基线 258 项）。
  - 剩余：内容类型预设、系统音频采集、Windows/Android 真机录屏权限与端到端联调、移动端实现（当前仅桌面端开放）。

- [~] **F-02 跨服务器直播广场**
  - 目标：实现直播申请、服主审批、标题/封面、在线状态、观看人数和跨服务器目录。
  - 验收：申请、批准、拒绝、开播、心跳、掉线、结束、封面校验、隐私和举报/下线流程均可测试。
  - 已实现（控制平面）：`control-plane/worker/src/routes/livestreams.js` 提供 9 个契约端点（公开目录/详情、申请、审批列表与决策、开播心跳、结束、viewer-token、举报），含封面 URL 校验、`livekitUrl`/STUN-only、host-or-streamer 鉴权、幂等与审计；`livestreams.test.js` 覆盖申请/批准/拒绝/开播/心跳/掉线/结束/观看人数/举报与跨服越权。定时维护将心跳租约过期（三次 15 秒心跳缺失）的 `live` 直播推进为 `offline`（`maintenance.js`，测试覆盖幂等与 `ended` 不复活）；公开目录仅在 `state='live' AND expires_at > now` 时列出。
  - 已实现（Flutter）：直播广场列表（搜索、下拉刷新、分页加载）、直播详情与观看页（观众举报入口，理由必填；详情可直达该服务器审批页并预填 ID）、结束直播；服主审批页 `livestream_requests_page.dart`（按服务器 ID 加载申请、批准/拒绝并填写理由、分页加载更多、错误重试），由直播广场「审批」入口进入，含 3 项 Widget 测试。
  - 剩余：服主主机实际推流与 LiveKit 房间/录制联动、观看人数由主机上报的周期任务、举报/下线后的实际媒体切断（状态推进已具备，客户端已可提交举报，媒体层撤销未实现）、真实 Cloudflare Cron 验证、Web 客户端直播广场与服主管理 UI。

- [~] **F-03 多路直播观看**
  - 目标：同时观看两路或更多直播，每路独立音量，支持独立窗口、拖动、缩放、全屏和平台支持时 PiP。
  - 当前已有（单路）：直播广场详情可进入 `LivestreamWatchPage`，以观众身份申请 `viewer-token`（`POST /v1/livestreams/{id}/viewer-token`）并仅订阅音视频，不加入频道、不发布麦克风；页面展示广播方摄像头画面（`VoiceRemoteCameraEvent`）、观看人数、静音/离开、连接中状态、失败分类与重试；每 30 秒上报观看心跳（服务端可指定 `nextHeartbeatSeconds`）。
  - 验收：Windows 独立窗口、Android 应用内悬浮和系统 PiP 分别测试；记录资源上限和设备兼容性。

### 阶段 G：Flutter 客户端、主题与体验

- [~] **G-01 Flutter 工程与平台构建**
  - 目标：建立可持续构建的 Windows/Android 工程，配置 CI、依赖锁定、路由、状态管理和 API 客户端。
  - 当前已有：`pubspec.yaml`、`analysis_options.yaml`、`.github/workflows/flutter.yml`（固定 Flutter 3.24.5，analyze/test）、脱敏错误/`Result`/日志核心工具、严格镜像 ADR-0002 的 33 字段五维状态模型与不变量、本地管理 IPC 抽象接口与请求模型、明确标注的占位页；`lib/features/control_plane/` 已实现 v1 契约接入层（全部 56 个控制平面端点、7 个主机数据面端点、错误信封与响应元信息、严格模型解析、内存会话存储、SHA-256、分块上传/续传、Range 流式下载），共 14 个测试文件 / 126 项测试。
  - 平台工程：`client/windows/` 与 `client/android/` 已由 `flutter create --platforms=windows,android --project-name zfvoice_client --org com.zfvoice .` 生成（应用显示名 ZFVoice；Android 主清单仅新增 `INTERNET` 权限；未添加签名密钥或其他权限）；既有 `lib/`、`test/`、`pubspec.yaml`、`analysis_options.yaml` 未被覆盖。
  - 验证：已在 Flutter 3.24.5 / Dart 3.5.4 运行 `flutter pub get`、`flutter analyze`（No issues found）与 `flutter test`（当前 208 项全部通过，含删除授权闭环新增的 9 项 API/主机/控制器测试与语音层 37 项）。`flutter build apk --debug` **已真实构建成功**（`build/app/outputs/flutter-apk/app-debug.apk`，约 126 MB，含 LiveKit/WebRTC 原生库；需 `ANDROID_HOME=C:\Android\sdk` 与 **JDK 17**：AGP 8.1.0 在 JDK 21 下 `jlink` 报 `ModuleTarget is malformed`，JDK 25 与 Gradle 8.3 不兼容）。原生 WebRTC 固定 `flutter_webrtc 0.12.5+hotfix.2`：0.12.6 起使用 Flutter 3.27+ 的 `TextureRegistry.SurfaceProducer`，在 Flutter 3.24.5 上编译失败。`flutter build windows --debug` **未通过**：`flutter doctor -v` 报告 Visual Studio 生成工具 2022 安装不完整，缺少可用的 C++ 工具链；未安装任何工具链，Windows 构建仍未验证。
  - 剩余：修复 Visual Studio C++ 工作负载后完成 Windows 构建与平台 smoke 验证；APK 尚未在真机/模拟器安装运行；真实 IPC 客户端与 UAC 提权交互、持久化会话存储、与真实控制平面/主机数据面联调；真实 5 GB 端到端验收。
  - 验收：干净环境可构建；基础 Widget、集成和平台 smoke tests 通过。

- [~] **G-02 主界面与核心交互**
  - 目标：迁移频道导航、成员列表、房间状态、聊天面板、未读提示、移动端聊天控制和响应式布局。
  - 要求：对照旧版逐项核对，不得因重做 UI 丢失已有操作。
  - 当前已有（基于 `ControlPlaneClient` 的真实调用，非静态假数据）：`--dart-define=ZFVOICE_API_BASE_URL` 注入与未配置引导页；登录/注册（密码可见性切换与确认密码校验）/退出与 401/`expired` 回登录页（错误展示 `ApiFailure.message` + `requestId` + 429 `Retry-After`）；服务器发现（cursor 分页/加载更多/空态/错误态、按名称/区域本地搜索与下拉刷新、最近访问记录（最多 8 条、可单条移除/清空）、通过 UUID 直接打开非公开服务器）与创建服务器（表单本地校验，失败保留输入）；服务器详情（简介/区域/状态/在线人数、服务器 ID 一键复制、编辑名称/简介/区域/公开性（本地长度校验）、二次确认删除）、频道列表（按名称/主题搜索与下拉刷新）/创建（可设人数上限，表单本地校验且失败保留输入）/加入/成员；频道设置（PATCH 名称/主题/可见性/密码/白名单开关/人数上限）与白名单读取、手动输入或从服务器成员选择、增删、覆盖保存、二次确认删除频道；服务器成员管理（分页、按昵称/用户 ID 搜索、按角色/封禁状态筛选、点击查看公开资料（聊天消息发送者与频道成员列表亦可打开）、设为/取消管理员、禁言 10 分钟/解除、永久封禁/解除、踢出）；聊天消息 cursor 分页、按内容/发送者搜索已加载消息（匹配计数与空结果提示）、长按复制/删除菜单、发送（新消息插到列表最前并自动回到最新位置；翻阅历史时显示未读浮层、回底部清零、键盘发送键）（显式 UUIDv7 幂等键，失败重试复用）、删除、语音房间内数据通道刷新信号；附件上传（`authorizeUpload` → `HostDataClient` → `AttachmentUploader`，流式分块 + 进度，支持取消（保留 `.part` 续传）并显示速率/剩余时间）与 Range 前 1 KB 预览；直播广场列表（搜索与下拉刷新）/详情/开播申请（UUID/标题本地校验，失败保留输入）/结束直播（二次确认）与观众模式观看（viewer-token 仅订阅、观看心跳）；设置页诊断信息（版本/协议/API 基址/会话到期，一键复制）；个人资料查看与 `If-Match` 版本更新（412 冲突提示并刷新）、头像 URL（HTTPS）与显示名/简介/状态消息本地长度校验、账户改密（当前密码校验、新密码长度与两次一致校验、服务端错误展示）、删除账户（输入用户名二次确认，成功后清除本地会话）；频道页语音房间面板（加入/离开、阶段状态、成员列表与说话高亮、麦克风开关、重试与重连提示、音频设置：麦克风/扬声器选择、降噪/回声消除/自动增益/高通滤波、PTT、成员音量与加入/离开提示音、桌面屏幕共享与本地/远端预览）；宽屏 `NavigationRail` / 窄屏 `NavigationBar` 响应式布局；右上角帮助入口与独立帮助页；资料页「打开设置」进入独立设置页；设置页外观支持主题模式、五种强调色、减少动画与自定义图片/GIF 背景（不透明度、模糊），OAuth 对话框可在系统浏览器打开授权链接。
  - 验证：`flutter analyze` 无问题；`flutter test` 361 项通过，其中控制器测试覆盖登录成功/失败、未认证、限流、分页加载更多、幂等键、退出清会话、412 冲突、附件分块上传、Range 预览、完整下载/断点续传/SHA-256 校验与删除令牌闭环，语音控制器测试覆盖加入顺序、Token 失败、401 清会话、连接超时重试、重复事件去重、说话/离开归约、重连阶段、意外断开、麦克风权限、设备枚举/切换/热插拔、音频处理开关、PTT 按住说话、成员音量、数据通道信号、重连补拉、屏幕共享与设置持久化，Widget 测试覆盖引导页、登录→服务器→频道→聊天主流程、空态/错误态、语音面板连接/失败/重连/音频设置/PTT/成员音量/提示音/屏幕共享、资料页改密、点击打开/返回关闭帮助页、设置页加载/自动保存/帮助跳转/主题与强调色/减少动画、OAuth 生成链接/回调/关联冲突提示、频道设置 PATCH/密码清除/新增密码/白名单增删保存/菜单入口、成员角色/禁言/封禁/解除/踢出与入口、窄屏与宽屏布局、未知路由占位页与“界面不展示会话令牌”。
  - 剩余：未做旧版控件逐项对照与截图/交互验收（保持未完成）；OAuth 已接入“系统浏览器打开或复制授权链接 → 粘贴回调 URL”的客户端流程（关联确认需先以密码登录，客户端当前只提示不自动处理）、直播心跳与结束、输入音量、屏幕共享内容类型/系统音频/移动端与真机联调、聊天发送失败保留列表态并可复用幂等键重试、消息展示本地时间与“已编辑”标记、移动端聊天控制的真机验收未做（客户端已实现频道内未读新消息提示：翻阅历史时累计、顶部浮层一键回到最新、回底部清零、键盘发送键）；主题已完成模式/强调色/减少动画与自定义图片/GIF 背景，视频背景未做；语音仅完成连接、麦克风、设备/处理设置、PTT、成员音量、提示音、桌面屏幕共享与本地设置持久化，聊天实时刷新仅在语音房间内通过数据通道触发，未与真实 LiveKit/控制平面/主机数据面联调。
  - 已实现（「我的服务器」入口）：服务器页顶部新增「我的服务器」分区（`GET /v1/servers/mine`），展示角色徽标（服主/管理员/成员/访客/未知）与在线/离线徽标（离线文案「主机离线」），离线或隐藏服务器仍可点击进入详情；mine 分区与公开发现列表状态互相独立（401/会话过期仍全局清退登录）；详情页离线时显示「主机离线，频道与语音可能不可用」提示条，频道列表失败仍保留独立错误与重试；公开发现列表标题改为「公开服务器（在线）」，搜索、最近访问与通过 ID 打开保持不变。新增 `MyServer` 严格解析、mine 控制器测试（成功/空/失败/401）与离线项进入详情、空态按钮的 Widget 测试；`flutter analyze` 无问题、`flutter test` 全绿；尚未与真实后端联调。
  - 验收：建立旧版控件/行为到新界面的映射和截图/交互测试。

- [~] **G-03 个人资料与设置**
  - 目标：迁移昵称、头像、输入输出设备、音频设置、PTT 快捷键、成员音量、加入/离开提示音、密码修改、退出登录等设置。
  - 验收：每项设置实际影响底层行为，重启后持久化规则符合设计。
  - 当前进展：昵称/头像 URL/简介/状态消息编辑与账户改密已接入；输入输出设备、采集处理、PTT、成员音量与提示音开关在语音房间内生效并写入 `voice_settings.json`；资料页新增「管理登录会话」入口（GET/DELETE `/v1/auth/sessions`，分页、当前设备标记、撤销前确认）、「第三方账号」入口（GET/DELETE `/v1/auth/oauth/identities`，分页、解绑确认与关联流程：回调 linkToken 后调用 `/v1/auth/oauth/link`）与「打开设置」入口，独立设置页可调整提示音、PTT（默认 F8）、屏幕共享默认画质、主题模式、五种强调色与减少动画，串行自动保存并在下次加入语音房间时生效，亦可跳转帮助页；头像文件上传、输入输出设备与采集处理的房间外设置页尚未迁移。

- [~] **G-04 主题、背景与 GPU 设置**
  - 目标：实现多主题、自定义背景、GIF/视频背景、动画和默认开启的 GPU 加速设置。
  - 验收：主题切换无明显卡顿；低性能设备有降级选项；背景资源和用户配置安全管理。
  - 当前进展：新增 `AppearanceController` 与 `appearance_settings.json` 持久化；设置页可选择跟随系统/浅色/深色、紫罗兰/青蓝/翡翠/琥珀/玫瑰五种强调色，并可开启“减少动画”作为低性能设备降级选项；应用根节点即时应用主题与强调色，减少动画通过 `MediaQuery.disableAnimations` 生效。
  - 当前进展（背景）：新增根背景层 `ui/widgets/app_background.dart`，支持本机 PNG/JPEG/WebP 与 GIF 动图作为全站背景，可调不透明度（5%–100%）与高斯模糊（0–24，0 即不产生模糊的 GPU 开销），图片缺失时直接回落主题底色；设置页提供路径输入、缩略图预览、滑杆调节与清除，路径写入 `appearance_settings.json`（version 2，旧版文件缺字段自动回落默认值）。
  - 剩余：视频背景（需引入视频解码与播放依赖）、独立的 GPU 加速开关（当前以“模糊为 0”等价关闭该项开销）、背景资源集中管理尚未实现。

- [x] **G-05 帮助与教程**
  - 目标：提供用户点击“？”后打开的帮助/教程入口。
  - 验收：不得自动弹窗或主动推送；内容与实际 UI 版本一致。
  - 当前进展：主界面右上角新增 `help-button`，仅在点击后 push `HelpPage`；内容覆盖账户与资料、服务器与频道、语音房间、桌面屏幕共享、附件上传/下载/续传和常见问题，并注明移动端屏幕共享尚未开放。
  - 验证：`flutter test` 361 项通过；`app_flow_test` 覆盖“启动时不出现帮助页、点击后打开、返回后关闭”。

### 阶段 H：Web 互通、更新与发布

- [ ] **H-01 Web 客户端迁移**
  - 目标：保留 Web 使用场景，并迁移到与 Flutter 相同的身份、频道、聊天、文件和 LiveKit 协议。
  - 验收：Web、Windows、Android 可登录同一账户并加入同一频道；不再依赖旧生产媒体链路。

- [~] **H-02 自动更新与版本兼容**
  - 目标：通过 GitHub Releases 检查和下载更新，用户确认后安装。
  - 要求：区分客户端、Go Host、LiveKit 和协议版本；升级前备份关键配置，失败可回滚；不使用 Cloudflare R2。
  - 当前已有（客户端侧）：`features/update/` 读取 `GET https://api.github.com/repos/zfsn114514/ZF-voice/releases/latest`，按 SemVer 比较当前版本（`core/app_info.dart` 的 `kAppVersion`），挑选当前平台安装包并读取 `sha256` 摘要；主版本不同时在设置页标注“需按迁移说明升级”；设置页「关于与更新」卡片显示当前版本/协议版本、检查更新、错误提示、下载安装包与打开发布页（外部链接走 `UrlOpener`）。检查只读版本信息，不自动下载或替换运行中的程序。
  - 剩余：Host/LiveKit/协议版本的独立升级编排、升级前配置备份与失败回滚、安装失败恢复与静默安装。
  - 验收：签名/摘要验证、断点下载、取消、安装失败回滚、数据保留和版本不兼容提示均有测试。

- [~] **H-03 安装包与发布流水线**
  - 目标：提供 Windows 安装/卸载包、Android 分发产物和版本化 Release。
  - 当前已有：`scripts/build_release.ps1` 执行 analyze/test（可跳过）→ `flutter build apk --release`，复制到 `build/release/zfvoice-<version>.apk` 并生成 `.sha256`；已验证可产出 release APK（0.1.0+1，42.2 MB）；Windows 安装包、签名与自动发布仍未完成。
  - 验收：干净系统安装、升级、卸载、数据保留、权限提升、杀毒软件误报风险和签名状态有记录。

- [ ] **H-04 发布候选版本端到端验收**
  - 目标：逐项完成 `DEVELOPMENT_SPEC.md` 第 16 节的全部验收标准。
  - 验收：Windows、Android、Web 真实设备互通；服务器部署与恢复；账户迁移；5 GB 附件；屏幕共享；直播广场和多路播放；升级回滚。所有未通过项必须公开列出，不得宣称正式完成。

## 6. 每个任务的完成定义（Definition of Done）

一个任务只有同时满足适用条件才能标记为完成：

1. 功能实现符合规格和架构约束。
2. 输入校验、错误处理、权限校验和资源清理齐全。
3. 有针对成功路径、失败路径和安全边界的测试。
4. 相关测试、格式化、静态检查和构建已运行并通过。
5. 涉及跨平台能力时，分别记录平台实现和测试结果。
6. 用户可见行为、API、配置或运维方式发生变化时，已更新对应文档。
7. 迁移功能已在 `MIGRATION_AUDIT.md` 更新状态和证据。
8. 不存在把占位实现、模拟数据或未接通 UI 标记为真实功能的情况。

## 7. 推荐的 Agent 工作提示

将以下要求与具体任务一起交给 Agent：

> 请先阅读仓库根目录 README，以及 docs/DEVELOPMENT_SPEC.md、docs/ARCHITECTURE.md、docs/MIGRATION_AUDIT.md、docs/AGENT_TASKS.md 和相关模块文档。检查当前代码与 CI，确认目标任务的真实状态，不要重复实现已有功能。只在 zfsn114514/ZF-voice 仓库工作，旧仓库 zfsn114514/ZFSN 仅作为只读参考。严格遵守产品需求、架构决策和安全约束。先说明本次任务的依赖、计划、涉及文件和测试，再实施。为成功、失败、权限和异常路径补充测试。完成后更新任务清单和迁移审计，运行可用的测试/构建，并准确报告已实现、已验证和未验证的部分。不得擅自删减功能、改变技术选型或把未验证能力描述为已完成。

## 8. 当前开发基线

本节是初始快照，不代替 Agent 每次接手时检查仓库：

- Go 主机服务已有 HTTP health/readiness 基础、Windows Service 基础、LiveKit 固定版本安装器、DPAPI Secret 存储（支持命名密文）、受保护目录 ACL、LiveKit 进程监管和健康探测；控制平面注册/心跳客户端（`server/internal/controlplane`）、DPAPI 持久化主机凭据与状态接入（ADR-0007）已实现；可选 HTTPS `/v1/host/*` 文件数据面（`server/internal/hostdata` + `filetransfer`）已接入主机进程，支持二进制签名校验、按方向带宽限制、按服务器/频道/用户维度的请求级限流（`X-RateLimit-*` 头与 429 `rate_limited` + `Retry-After`）以及 Worker 签发、主机本地验签的 `download_token` 下载授权与 `X-Attachment-Delete-Token` 删除授权（下载仅 GET/Range，删除仅 Bearer 删除令牌），仍缺真实端到端验收。
- 本机管理操作已改为通过受保护 IPC（Windows Named Pipe DACL + 令牌提权核验 + 会话/序列号/时间戳防重放）执行，HTTP 只保留只读 `/healthz` 与 `/readyz`；A-01 已通过 GitHub Actions #98 验证。
- A-02 已在受保护 IPC 上提供 `host.status` 与 `livekit.status`，按五个独立维度上报管理 API、LiveKit 进程、LiveKit 健康、控制平面注册与公网可达；`/readyz` 仍只表示管理 API 就绪，真实注册与 UDP 媒体可达仍分别保持 `unconfigured` / `unverified`。
- 跨平台 API 契约 v1 已冻结于 `docs/API_CONTRACT.md` 与 `docs/contracts/`（B-01，ADR-0003），含 OpenAPI 3.1、25 个 JSON Schema 与契约一致性测试；Host 数据面 7 个 `/v1/host/*` 端点由 Go 主机实现，控制平面 56 个端点由 Worker 实现。
- D1 数据模型与版本化迁移已设计并通过本地 SQLite 迁移测试（B-02，ADR-0004，详见 `docs/DATA_MODEL.md`；迁移 0001–0005，含 0005 OAuth 表）。
- Cloudflare Worker 控制平面（B-03/B-04/C-01/E-01/F-02）已实现 56 个控制平面端点（含 5 个 OAuth 端点、旧哈希登录透明升级）并通过 184 项 Node 测试（内存 D1 适配器真实执行迁移）；旧 `voice_*` 一次性账户迁移脚本 `control-plane/tools/legacy-account-migration.mjs` 已实现；`scheduled` 定时维护已实现过期消息（90 天保留）清理、过期会话/幂等/OAuth 状态清理与直播掉线置 `offline`。Google ID token 已用 WebCrypto 做本地 RS256 验签、Steam OpenID 断言已改为 fail closed（仅接受 Steam `check_authentication` 确认的完整断言）。未在真实 Workers/D1/Cron 部署验证，也未与真实 Google/Steam 联调；访客凭据签发在契约与 schema 中无定义，属已记录缺口；Steam 登录因冻结契约 `code` ≤512 字符无法承载完整断言而暂不可用。
- Flutter 已建立工程骨架、已冻结五维状态模型与本地管理 IPC 抽象接口，并在 `features/control_plane/` 补齐 v1 契约接入层（控制平面 56 个端点、主机数据面 7 个端点、分块上传/续传与 Range 下载）；已生成 `client/windows/` 与 `client/android/` 平台工程，`flutter build apk --debug` 真实构建成功，Windows 构建因 Visual Studio C++ 工具链不完整仍未验证；业务界面已接入契约客户端（账户、服务器、频道、聊天、附件、直播、资料、响应式导航、语音房间与音频设置、频道设置/白名单、成员治理、帮助页、独立设置页、基础主题与 OAuth 手动回调），已在 Flutter 3.24.5 通过 `flutter analyze` 与 261 项 `flutter test`（G-01/G-02 部分完成）。OAuth 自动浏览器回调与关联确认后登录、自定义背景/GIF/视频背景、输入音量/成员独立音量真机、屏幕共享系统音频、持久化会话存储、真实服务联调与旧版控件逐项对照仍未完成。
- 5 GB 文件传输核心引擎（`server/internal/filetransfer`，分块上传/续传/流式校验/二进制签名校验/原子提交/单段 Range 下载/配额/过期清理）、主机 HTTPS 数据面、上传/下载带宽限制与按维度请求级限流（`X-RateLimit-*` 响应头、429 `rate_limited` + `Retry-After`）已实现并通过 Go 单元测试，下载与删除授权已实现 Worker 在 `Attachment.downloadUrl` 嵌入 300 秒 `download_token`、并在元数据读取响应头向上传者或 `owner`/`admin` 签发 `X-Attachment-Delete-Token` 删除令牌，主机 `DownloadTokenPolicy` 本地验签（下载仅 GET/Range，删除仅 Bearer 删除令牌，类型不匹配 403），但仍缺真实 5 GB 端到端验收；聊天持久化策略的 Worker 消息端点已实现，Web 统一媒体迁移与正式安装更新流程仍未完成。
- 最近 CI 是否通过，必须以 GitHub Actions 当前运行结果为准；历史成功不能代替最新提交验证。

---

**重要：** 任务清单是执行路线图，不是对功能已经存在的声明。任何任务的完成状态都必须由代码、测试和目标平台验收证据支持。
