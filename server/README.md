# ZFVoice Go 自托管主机服务

这是新项目的 Go 自托管主机服务，不是旧版 Node 启动器的直接移植。

## 当前已实现

- 本机管理操作统一走受保护的 IPC 通道（`server/internal/ipc`），安全设计见 [ADR-0001](../docs/architecture/decisions/0001-local-management-ipc.md)。
- Windows 使用 Named Pipe（默认 `\\.\pipe\ZFVoiceHost.Mgmt.v1`）：
  - 受保护 DACL `D:P(A;;GA;;;SY)(A;;GA;;;BA)` 仅允许 LocalSystem 与 Builtin Administrators，且核验客户端模拟令牌必须已提权（拒绝 UAC 非提权 filtered token），拒绝匿名/仅识别级模拟级别客户端；
  - 拒绝远程 SMB 客户端（`PIPE_REJECT_REMOTE_CLIENTS`），首实例独占（`FILE_FLAG_FIRST_PIPE_INSTANCE`）防同名管道抢占；
  - 每连接随机 `session`（常量时间比对）、递增 `seq` + 128 槽 `id` 去重 + ±30s 时间戳窗口防重放，协议版本协商（当前版本 1），严格 JSON 与 64 KiB 单帧上限，握手/空闲/请求超时与并发连接上限，内部错误统一脱敏。
- 非 Windows 开发环境提供 Unix 域套接字替代（`0600` 权限，Linux 额外校验 `SO_PEERCRED` UID），仅供开发与单元测试，非生产等价物。
- 基于 Go 标准库的本机 HTTP 只读健康接口，默认只监听本机回环地址 `127.0.0.1:17890`，拒绝公网或局域网监听；不提供任何 HTTP 管理路由。
- `GET /healthz`：返回健康状态、版本和 UTC 时间。
- `GET /readyz`：返回本机管理 API 的就绪状态；**不代表 LiveKit 媒体服务已经就绪**。任何 `/status`、`/livekit` 等 HTTP 状态路径均返回 404。
- IPC 内建只读动作：`ping`、`host.info`（返回版本、平台、`service_mode`、协议版本、启动时间/运行时长，绝不返回密钥）、`host.status`（五维状态快照）与 `livekit.status`（仅进程与健康子树）；后两者要求管理员权限且不接受业务参数。管理动作须通过 `ipc.Server.RegisterAction` 注册并经握手授权与 `RequireAdmin` 检查。状态契约见 [ADR-0002](../docs/architecture/decisions/0002-host-livekit-status-api.md)。
- 五维状态严格区分：管理 API 存活、LiveKit 子进程运行、LiveKit 健康就绪、控制平面注册、公网可达。进程运行不代表健康就绪；本地健康不代表公网可达或已注册。控制平面注册已接入（见下文与 [ADR-0007](../docs/architecture/decisions/0007-host-controlplane-registration.md)）：未配置 `ZFVOICE_CONTROL_PLANE_URL` 时如实报告 `unconfigured`，配置后报告 `registering`/`registered`/`failed` 及脱敏原因；公网可达默认 `unverified`，配置 `ZFVOICE_PUBLIC_URL` 后经 SSRF 安全 HTTPS/TCP 探测与 15 秒单飞缓存上报，且该探测不能证明 UDP 媒体端口可达。
- 管理 API 与 LiveKit 监管故障解耦：LiveKit 安装、启动或监管失败时管理 API 仍存活并报告 `failed` 与脱敏错误；管理 IPC 绑定失败时立即取消 LiveKit，不留无人监管的孤儿进程。
- 收到停止信号时按有序停机策略关闭：先停止管理 API 与 IPC 监听并释放管道名，再停止 LiveKit 子进程，最后在超时后按有上限的宽限期强制终止；总预算默认 40 秒（小于 SCM WaitHint 45 秒），停机失败返回非零状态而不掩盖为成功，并支持立即停止后使用同一管道名重启。
- Windows Service 基础集成：安装、卸载、启动、停止、重启和状态查询。
- Windows 服务默认配置为自动启动。
- Windows Service 收到停止请求时，会取消服务上下文并等待 HTTP 服务优雅关闭。
- Windows 服务异常退出恢复策略：默认依次延迟 10 秒、30 秒、60 秒重启，后续不再自动重启；手动停止不会触发恢复。恢复策略可通过环境变量配置（仅 `service install` 生效），带最大值/次数上限，与 LiveKit 子进程监管预算相互独立，避免重启风暴。详见 [ADR-0005](../docs/architecture/decisions/0005-windows-service-runtime.md)。
- Windows 应用事件日志（来源 `ZFVoiceHost`）：记录启动/停止/故障/恢复/LiveKit 生命周期事件，消息长度受限并严格脱敏（不写入密钥、Token 或私密 URL）；非 Windows 平台安全降级。
- 防火墙最小权限规则清单仅用于审计与评审（`hostruntime.FirewallManifest`），不会调用 `netsh` 或修改系统防火墙；实际放行必须以目标 LiveKit 版本的工程验证和安装包回滚设计为准。
- LiveKit v1.14.1 Windows AMD64 官方发行资产已固定版本与 SHA-256；安装器会先校验整个 ZIP，再安全提取指定可执行文件。
- LiveKit 子进程管理器已实现：启动、状态查询、停止、日志输出和单备份日志轮转；Windows 使用 Job Object 管理进程树，关闭 Job 时自动清理其子进程。
- LiveKit supervisor 已接入 Windows 主机服务：服务启动时检查固定版本，缺失时下载并校验官方发行包；读取或首次生成 DPAPI 保护的 API 凭据，写入受限目录中的配置文件，启动 LiveKit 并等待健康探测，异常退出后按上限执行指数退避重启。
- LiveKit 配置生成器可生成随机 API key/secret，并渲染当前单节点、无 TURN 的端口配置；它只返回配置内容，不会擅自将密钥写入磁盘。
- Windows DPAPI 加解密与密钥持久化已实现并接入服务启动：密钥使用 LocalSystem 用户范围 DPAPI 保护，密文原子写入 ProgramData 下的专用目录；目录创建时显式设置仅 SYSTEM 与 Administrators 可访问的受保护 DACL，读取时会核验目录所有者、DACL、ACE 类型、SID 和权限掩码。LiveKit YAML 与日志也保存在该受限目录内。

## 本地开发运行

需要 Go 1.23 或更新版本：

```bash
go test ./...
go run ./cmd/zfvoice-server
```

然后访问 `http://127.0.0.1:17890/healthz` 查看只读健康状态。

可以更改健康检查端口（必须继续绑定回环地址）或指定 IPC 管道名：

```bash
ZFVOICE_LISTEN_ADDR=127.0.0.1:17891 ZFVOICE_PIPE_NAME=\\.\pipe\ZFVoiceHost.Dev go run ./cmd/zfvoice-server
go run ./cmd/zfvoice-server -listen 127.0.0.1:17891 -pipe \\.\pipe\ZFVoiceHost.Dev
```

通过受保护 IPC 查询本机运行状态（Windows 下需**以管理员身份运行**终端）：

```powershell
.\zfvoice-server.exe status
# 仅输出 LiveKit 进程与健康状态：
.\zfvoice-server.exe status -livekit
# 自定义管道名时：
.\zfvoice-server.exe status -pipe \\.\pipe\ZFVoiceHost.Dev
```

可选配置公网入口用于 HTTPS/TCP 可达探测（仅允许 `https` 且解析出的全部 IP 必须非私网/回环/CGNAT/链路本地，不跟随重定向）：

```bash
ZFVOICE_PUBLIC_URL=https://voice.example.com:8443 go run ./cmd/zfvoice-server
```

若宿主/CI 需要验证 Linux 下的开发回退，可在 Linux 上运行 `go test ./...`（自动使用临时 Unix 域套接字路径测试 `Listen`/`DialClient` 与协议安全用例）。

### 控制平面注册与心跳（C-01）

配置 `ZFVOICE_CONTROL_PLANE_URL` 后，主机使用 `server/internal/controlplane` 注册并发送心跳，状态写入 `host.status` 的 `registration` 维度：

| 环境变量 | 说明 |
| --- | --- |
| `ZFVOICE_CONTROL_PLANE_URL` | 控制平面 HTTPS 源（仅 `https://`，拒绝明文与带路径/查询的 URL） |
| `ZFVOICE_ENROLLMENT_TOKEN` | 一次性注册令牌；注册成功后返回的 `serverId`/`hostToken` 持久化到凭据存储 |
| `ZFVOICE_SERVER_ID` / `ZFVOICE_HOST_TOKEN` | 可选预置主机凭据（必须成对配置，且需要 `ZFVOICE_CONTROL_PLANE_URL`） |
| `ZFVOICE_LIVEKIT_URL` | 注册时上报的 `wss://` 媒体信令地址 |
| `ZFVOICE_PUBLIC_HOST` | 可选公网上报主机名 |

- 凭据优先级：显式环境变量 → `CredentialStore`（Windows 服务模式下为 DPAPI 保护的命名密文 `host-credentials`）→ `ZFVOICE_ENROLLMENT_TOKEN`。
- 心跳失败按 0.5–60 秒指数退避并遵守 `Retry-After`；收到 401/403/404/409/410 立即停止并报告 `failed`（脱敏）。主机令牌 1 小时过期，成功心跳会滑动续期；离线超过 TTL 需服主轮换后重新配置，主机当前不自动轮换。
- 控制台模式不持久化注册凭据（DPAPI 仅服务账户可解）；真实环境联调尚未完成。

### 主机文件数据面（E-02/E-03）

主机可选用独立 HTTPS 数据面监听提供 7 个契约 `/v1/host/*` 端点（创建/查询/分块/完成/中止上传，附件下载与删除）。数据面与只读健康监听完全独立：

| 环境变量 | 说明 |
| --- | --- |
| `ZFVOICE_DATA_LISTEN_ADDR` | 数据面监听地址（如 `0.0.0.0:8443`）；为空则完全关闭数据面 |
| `ZFVOICE_DATA_ROOT` | 附件数据卷根目录（必需） |
| `ZFVOICE_UPLOAD_TOKEN_SECRET` | 与 Worker `UPLOAD_TOKEN_SECRET` 共享的 HMAC-SHA256 密钥，至少 32 字节（必需，绝不记录） |
| `ZFVOICE_DATA_TLS_CERT` / `ZFVOICE_DATA_TLS_KEY` | PEM 证书链与私钥（必需；TLS 1.2+，不接受明文 HTTP 承载令牌） |
| `ZFVOICE_SERVER_ID`（或已持久化的注册凭据） | 用于绑定 upload token 的 `serverId` |
| `ZFVOICE_DATA_UPLOAD_BPS` / `ZFVOICE_DATA_DOWNLOAD_BPS` | 可选；上传/下载聚合带宽上限（字节/秒，非负整数，`0` 或缺省不整形）。并发分块 PUT 与下载共享各自方向的令牌桶，超出带宽时阻塞读取/写入形成背压，不返回 429 |
| `ZFVOICE_DATA_UPLOAD_SERVER_REQUESTS_PER_MINUTE` / `ZFVOICE_DATA_UPLOAD_CHANNEL_REQUESTS_PER_MINUTE` / `ZFVOICE_DATA_UPLOAD_USER_REQUESTS_PER_MINUTE` | 可选；上传方向按服务器/频道/用户每分钟请求数上限（非负整数）。开启数据面且未设置时默认 `6000` / `2400` / `1200`；显式 `0` 关闭该维度 |
| `ZFVOICE_DATA_DOWNLOAD_SERVER_REQUESTS_PER_MINUTE` / `ZFVOICE_DATA_DOWNLOAD_CHANNEL_REQUESTS_PER_MINUTE` / `ZFVOICE_DATA_DOWNLOAD_USER_REQUESTS_PER_MINUTE` | 可选；下载/删除方向按服务器/频道/用户每分钟请求数上限（非负整数）。开启数据面且未设置时默认 `3000` / `1200` / `600`；显式 `0` 关闭该维度 |

- 数据面仅在以上配置全部有效时启动；配置/证书/存储/RootDir 任一步失败时主机在绑定任何监听前退出，不会半启动。
- 上传令牌由 Worker 签发（900 秒 TTL，HMAC-SHA256），主机校验 `typ/serverId/iat/exp/maxBytes/chunkSize` 与常量时间签名。附件下载使用 Worker 在 `Attachment.downloadUrl` 中嵌入的 `download_token`（300 秒 TTL，同为 HMAC-SHA256，`typ=zfvoice-download-v1`，绑定 `attachmentId/serverId/channelId/uploaderId/userId/iat/exp/jti`）：主机默认安装 `hostdata.DownloadTokenPolicy` 本地常量时间验签，可经 `download_token` 查询参数或 `Authorization: Bearer` 提交（两者同时出现返回 400 `bad_request`；查询参数仅允许 GET），只允许下载令牌绑定的附件且 `serverId` 必须等于本机绑定服务器（不匹配 403），签名/格式非法 401、过期 401 `expired`。附件删除使用 Worker 仅在调用者为上传者或服务器 `owner`/`admin` 时、通过 `GET /v1/attachments/{attachmentId}` 响应头 `X-Attachment-Delete-Token` 返回的删除令牌（同为 300 秒 TTL、同一签名密钥，`typ=zfvoice-delete-v1`）：只接受 `Authorization: Bearer`，只授权 DELETE 其绑定的附件；下载令牌不能删除、删除令牌不能下载（类型不匹配 403），`download_token` 查询参数出现在 DELETE 上返回 400。自定义 `AttachmentPolicy` 可替换内置策略。
- 数据面运行期间每 10 分钟自动清理过期上传会话的临时分块与暂存文件并释放配额（`CleanupExpired`，过期状态元数据保留为 `expired`）。
- 主机启动时在绑定任何监听前对数据卷执行一次全盘对账（`filetransfer.Engine.Reconcile`，幂等）：删除无 `session.json` 的残留上传目录；删除 `.part`、`assemble.tmp`、`*.tmp` 原子写临时文件、活跃会话中未记录的分块文件以及终态会话的临时文件（已记录分块保留）；删除无元数据的孤儿对象、已标记删除却仍残留的对象文件，以及未被任何已完成会话引用的孤儿附件（元数据+对象，配额释放原因 `reconciled`）；对元数据存在但对象缺失的附件写入删除墓碑并释放配额（原因 `deleted`）。已记录分块缺失/大小不符的会话、对象与元数据大小不一致的活附件只记入报告不自动修改（日志记录不一致计数，需人工处理）；对账中的单条失败记录告警而不掩盖，也不阻止其余附件继续可访问。
- 状态码与错误信封遵循冻结契约（23 个错误码、`X-Protocol-Version`、`X-Request-Id`、`Cache-Control: no-store`）；创建/完成幂等响应默认持久化到数据卷 `<数据卷根目录>/idempotency/`（`host.Run` 自动装配）：记录以缓存键的 SHA-256 命名、内容只含键哈希/请求体哈希/状态/响应体/过期时间（不含原始键、`Idempotency-Key` 或上传令牌），以 `0600` 权限经临时文件 + `fsync` + 重命名原子写入，最多保留 4096 条、TTL 24 小时（超出按最接近过期淘汰并删除对应文件）；打开时清理过期与键哈希不匹配的记录、清掉残留 `.tmp-*`，损坏/未知字段/超长/未知文件被忽略而不阻止启动。主机重启后同一 `Idempotency-Key` 与相同请求体重放原响应并带 `Idempotency-Replayed: true`，不同请求体仍返回 409 `idempotency_conflict`；写盘失败只降级为进程内重放，不影响在线响应。
- 上传/下载带宽限制按方向共享令牌桶整形（每方向默认突发一秒流量、单方向上限 64 MiB；0 表示不限速）；分块请求体与下载响应体以 32 KiB 粒度计费并形成背压，客户端断开时等待随请求上下文取消。JSON 控制请求（创建/查询/完成/中止）不受带宽整形影响。
- 二进制签名校验（`filetransfer.DefaultContentValidator`）在块 0 写入与完成时执行，非法前缀返回 415 `unsupported_media_type` 且不推进会话。
- 请求级速率限制：上传方向（创建/查询/写块/完成/中止）与下载/删除方向各有三个独立的固定一分钟窗口内存计数桶（服务器、频道、用户维度）；任一维度超限即返回 `429 rate_limited` 与整数秒 `Retry-After`（≥1），且在被拒前不读取请求体、不触碰会话/幂等缓存/引擎状态。所有数据面响应（含错误、405、未认证与未启用维度）都带 `X-RateLimit-Limit/Remaining/Reset`：未经过限流桶的响应（鉴权失败、版本不支持、未知路由等）返回 `0/0/0` 哨兵且不消耗额度，已认证请求上报生效桶中最紧的一组值（`Reset` 为 Unix 秒）；非 429 响应不含 `Retry-After`。桶为进程内存有界（上限 10000，按插入顺序淘汰最旧），重启/多实例不共享；延迟或带宽整形在 429 之后判定，超限请求不进入带宽等待。默认值见上表，负值/非法值使主机启动失败，仅设置限流而数据面未启用也视为配置错误。
- 尚未实现：真实 5 GB 与真实网络断点续传端到端验收、运行期周期性孤儿对账（当前仅启动时对账；不一致条目仅报告不自动修复）、多段 Range（当前拒绝）、跨重启的请求限流计数与跨实例共享的幂等缓存/配额（幂等记录仅本机单实例可重放，重放出的创建响应可能指向已过期或已中止的上传会话）。详见 [ADR-0006](../docs/architecture/decisions/0006-host-file-transfer.md) 与 [ADR-0007](../docs/architecture/decisions/0007-host-controlplane-registration.md)。

## Windows 服务操作

请先将程序构建为 Windows 可执行文件。安装和卸载服务需要管理员权限。

在程序所在目录打开终端，执行：

```powershell
.\\zfvoice-server.exe service install
.zfvoice-server.exe service start
.zfvoice-server.exe service status
.zfvoice-server.exe service stop
.zfvoice-server.exe service restart
.zfvoice-server.exe service uninstall
```

服务名称为 `ZFVoiceHost`，显示名称为“ZFVoice 主机服务”，安装后默认随 Windows 自动启动。

## 当前安全边界与限制

- 管理操作不经过 HTTP；HTTP 仅绑定回环地址并提供只读 `/healthz`、`/readyz`。若受保护 IPC 管道无法绑定（例如同名管道已存在），宿主进程会直接退出，不会退化为仅提供 HTTP 的半启动模式。
- **权限与 UAC 约束**：管理 IPC 仅允许 `LocalSystem` 或已提权的 `Administrators` 成员访问。普通标准用户以及以非提权方式启动的管理员进程都会被拒绝（`forbidden` 或系统 `ERROR_ACCESS_DENIED`）。因此管理客户端/CLI 当前需要“以管理员身份运行”；后续若需非提权 UI 管理体验，将单独设计受控提权流程，不会放宽管道 DACL。
- 非提权桌面 Flutter UI 直连 IPC 的提权引导/助手尚未实现；UI 仍不得读取或解密服务的 DPAPI 密钥。
- LiveKit 控制等具体业务管理动作尚未逐个迁移到 IPC（目前内建 `ping`、`host.info`、`host.status`、`livekit.status` 与可扩展 `RegisterAction` 框架）；控制平面注册/心跳已接入，真实 Control Plane 环境端到端联调尚未在目标主机完成。
- LiveKit 安装、进程监管和健康探测已接入 Windows 主机服务生命周期；首次启动需要访问 GitHub 下载固定版本的 LiveKit。
- Windows 已使用 Job Object 终止 LiveKit 进程树；尚未实现 LiveKit 应用层优雅关闭。若宿主环境不允许将子进程加入 Job Object，LiveKit 启动将失败，而不会降级为可能遗留进程的模式。
- LiveKit v1.14.1 `GET /` 就绪探测（HTTP 200 表示节点就绪，非 200 视为未就绪）已接入 supervisor；服务启动和真实网络环境仍需在目标 Windows 主机验收。
- LiveKit supervisor 在应用内最多执行 5 次指数退避重启；Windows 服务管理器另有可配置且有上限的递增延迟恢复（默认 3 次）。两层策略仍需在真实 Windows 主机验收；停机失败返回非零码是否触发 SCM 恢复、以及 40 秒停机预算与 45 秒 WaitHint 的配合也需真机核验。
- 已实现 Windows 事件日志写入逻辑与脱敏（单元测试注入 sink 验证），真实 Windows Application 日志写入、安装包提权界面和升级回滚尚未在目标主机验收。
- 服务管理命令需要管理员权限；目前没有图形化服务管理 UI。
- 不要将本机监听地址改为公网或局域网地址。

## 后续实现顺序

1. 在桌面端明确提权交互并接入五维状态面板，随后将 LiveKit 控制动作接入已认证的 IPC。
2. 在真实 Windows 主机验证 DPAPI/ACL、IPC DACL 与 LocalSystem 服务联调、LiveKit 首次下载、端口放行和公网连通性。
3. 在真实 Windows 主机验收服务恢复策略、事件日志、防火墙最小权限规则应用、图形化安装器和升级回滚。
4. 服务器注册、心跳和服务器级权限策略。
5. CPU、内存、磁盘、带宽指标、配额和服主仪表盘接口。


Windows 服务身份：安装时显式配置为 `LocalSystem`。DPAPI 当前使用用户范围保护，因此密钥只能由该服务身份解密；管理 UI 不应直接读取或解密服务密钥，管理请求通过受认证的 Named Pipe IPC 请求服务完成（UI/CLI 端需具备相应权限，详见上文 UAC 约束）。


### LiveKit 发行版安装器

- 已加入 LiveKit Server `v1.14.1` Windows AMD64 固定版本安装器：下载官方 ZIP 后先验证 SHA-256，再仅提取 `livekit-server.exe` 到独立版本目录。
- 下载体积、可执行文件解压体积均有限制；拒绝非 HTTPS 地址、摘要不匹配、重复版本目录和重复可执行文件条目。
- Windows Service runtime 会在首次启动时调用安装器下载并部署固定版本；目前尚无图形化安装向导，也尚未完成真实 Windows 主机的网络/防火墙端到端部署验证。
