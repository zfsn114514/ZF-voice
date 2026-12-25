# ADR-0001：本机管理接口采用带严格 DACL 与令牌核验的 Named Pipe IPC，HTTP 仅保留只读健康检查

- 状态：已接受（代码与自动化安全测试已落地；Windows 安装后真实服务部署验收见任务 A-03）
- 关联任务：A-01（本机管理接口认证与 IPC）、A-02（LiveKit 与主机状态 API，后续）

## 背景与威胁模型

Go 主机服务以 Windows Service `ZFVoiceHost`（LocalSystem）运行，持有以 LocalSystem 用户范围 DPAPI 加密的 LiveKit 凭据，并监管 `livekit-server.exe` 子进程。未来 Flutter 管理界面会作为普通桌面进程启动。

若直接沿用回环 HTTP 管理操作，面临以下风险：

- 回环 TCP 端口（`127.0.0.1:17890`）上的 HTTP 请求没有操作系统级调用者身份，本机任意低权限进程都可以连接。
- 静态 Bearer Token 若以普通用户可读方式存放在配置/环境变量中，低权限进程可直接读取；若存在密钥泄露或日志打印，令牌即被永久冒用。
- 客户端在请求 JSON 中自报 `user_sid`、`is_admin` 等字段不可信。
- 同名 Named Pipe 可被低权限进程提前抢占（pipe squatting）或通过 SMB 远程访问；Windows 命名管道还有“必须先读到客户端数据才能模拟客户端令牌”（Win32 错误 1368）和 `SecurityIdentification`/`SecurityAnonymous` 模拟级别陷阱。
- 管理员账户在 UAC 下默认运行的非提权令牌（filtered token）中，`BUILTIN\Administrators` 仅作为 `SE_GROUP_USE_FOR_DENY_ONLY` 组存在。

## 决策

### 1. 管理通道与 HTTP 边界

- 所有管理操作只通过受保护的 `server/internal/ipc` 本机 IPC 通道执行。
- HTTP（默认 `127.0.0.1:17890`，拒绝非回环绑定）仅保留 `GET /healthz` 与 `GET /readyz`，响应 JSON 结构保持不变：
  - `/healthz` 返回服务名、版本与 UTC 时间；
  - `/readyz` 仅返回 `{"ok":true,"ready":true}`，**只表示 Go 管理 API 存活**，不代表 LiveKit 就绪（LiveKit 独立状态接口属于 A-02）。
  - 非 GET 请求到健康路径返回 405；其余任何路径（如 `/admin`、`/config`、`/livekit`）一律返回 JSON 404。HTTP 不解析 Bearer Token，也不执行任何管理动作。
- `host.Run` 同步绑定 IPC 和 HTTP 两个监听器；任一绑定失败（特别是 IPC 管道名已被占用）都会关闭已绑定资源并整体退出，**绝不降级为仅提供 HTTP 的“半启动”状态**。

### 2. Windows Named Pipe 安全属性

- 默认端点：`\\.\pipe\ZFVoiceHost.Mgmt.v1`（可用环境变量 `ZFVOICE_PIPE_NAME` 或启动参数 `-pipe` 覆盖，仅限单层合法字符集 `[A-Za-z0-9._-]` 的管道路径，拒绝 UNC 远程主机路径和特殊字符）。
- DACL：SDDL `D:P(A;;GA;;;SY)(A;;GA;;;BA)`。
  - `P`（Protected）：禁止从父对象继承额外 ACE；
  - 仅两条允许 ACE：`LocalSystem`（`S-1-5-18`）与 `Builtin Administrators`（`S-1-5-32-544`），权限均为 `GENERIC_ALL`；
  - 不写死 `O:SY` 所有者字段，避免非 LocalSystem 身份（例如管理员控制台调试或 CI 测试进程）创建管道时因无 `SeRestorePrivilege` 触发 `ERROR_INVALID_OWNER`；所有者由 Windows 默认设为创建者，访问控制由受保护 DACL 强制。
- 管道模式包含 `PIPE_REJECT_REMOTE_CLIENTS`（`0x8`），拒绝远程 SMB 客户端打开本机管理管道。
- 首实例使用 `PIPE_ACCESS_DUPLEX | FILE_FLAG_FIRST_PIPE_INSTANCE`：若同名管道已存在，`Listen` 直接失败，防同名管道抢占并保证同一时刻只有一个服务实例持有该端点；后续管道实例使用普通 `PIPE_ACCESS_DUPLEX`，并在每次 accept 后预创建下一个实例，保证连接连续性。

### 3. OS 令牌核验与模拟安全规则

`PeerIdentity` 完全由服务端从内核查询构造，绝不信任客户端自报：

- **读取 `hello` 后再模拟**：Windows 要求服务端先从命名管道读到数据后才能模拟客户端（否则返回 1368 `ERROR_CANNOT_IMPERSONATE`）。因此 `pipeListener.Accept` 只返回字节流与占位身份；`pipeStream` 实现内部 `peerResolver`，由 `serveStream` 在读取并通过严格 JSON 解析 `hello` 帧之后、执行 `Authorizer` 之前调用 `ResolvePeer()` 一次性解析真实身份（`sync.Once`）。
- **线程固定与绝不回退到自身令牌**：模拟前 `runtime.LockOSThread()`，退出时先 `windows.RevertToSelf()` 再 `runtime.UnlockOSThread()`，防止带客户端身份的线程回到 Go 线程池。
  - 通过 `advapi32.dll!ImpersonateNamedPipeClient` 模拟；失败（含 `SECURITY_ANONYMOUS` 等不可模拟客户端）直接返回零权限身份并被拒绝。
  - `OpenThreadToken(CurrentThread(), TOKEN_QUERY, openAsSelf=false, &tok)` 必须 `openAsSelf=false`，避免错误地打开 LocalSystem 自身的进程令牌。
  - 校验 `TokenImpersonationLevel >= SecurityImpersonation`，显式拒绝 `SecurityAnonymous` 与 `SecurityIdentification`（识别级别令牌只能查身份、不能被服务端当作已认证管理会话使用）。
- **提权管理员判定**：
  - `IsSystem`：令牌用户 SID 等于 `S-1-5-18`。
  - `IsAdmin`：遍历 `GetTokenGroups()`，找到 `S-1-5-32-544` 且 `SE_GROUP_ENABLED` 置位、`SE_GROUP_USE_FOR_DENY_ONLY` 未置位（UAC 非提权 filtered token 自然不满足）。
  - `Elevated`：`tok.IsElevated()` 为真，或为 SYSTEM，或为非 Limited（`TokenElevationType != 3`）的内置管理员组令牌。
  - 授权策略 `LocalAdminPolicy`：仅允许 `IsSystem || (IsAdmin && Elevated)`；动作级 `RequireAdmin` 使用同一判定作为纵深防御。
- PID 由 `GetNamedPipeClientProcessId` 获取，可执行文件路径由 `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION)` + `QueryFullProcessImageName` 读取，仅作审计/诊断信息，不作为单独的授权依据。

### 4. 协议帧、版本协商、会话与防重放

- 帧格式：4 字节大端无符号长度前缀 + UTF-8 JSON；单帧长度必须在 `1..65536`（`MaxMessageBytes`）字节内，读长度头后即检查、超限立即拒绝不分配 body 缓冲。
- JSON 严格解析：`DisallowUnknownFields` 且禁止单帧尾随第二个 JSON 值（例如注入 `"is_admin":true` 或拼接帧会被直接拒绝）。
- 版本协商：`ProtocolVersion = MinProtocolVersion = MaxProtocolVersion = 1`。版本不符返回 `unsupported_version` 并附带 `min_version` / `max_version`，随后关闭连接。
- 握手（默认 5s 超时）：
  - 客户端发送 `hello`（`version`、`type="hello"`、`client`、`nonce`：16–128 位字母数字/十六进制随机串）。
  - 授权失败返回 `forbidden` 并关闭；通过后返回服务端生成的 32 字节随机 hex `session`、16 字节随机 `server_nonce`、回显 `client_nonce`（客户端用常量时间比对校验）、`server_time`、版本范围与已核验 `PeerIdentity`。
- 会话与防重放：
  - `session` 每连接独立、仅用内存保存，不落盘、不写日志、不跨连接复用；请求中的 `session` 用 `subtle.ConstantTimeCompare` 比对。
  - 每个请求携带 `seq`（从 1 开始严格连续递增：重复/回退返回 `replay_rejected`，跳号返回 `bad_request`）、随机 `id`（在 128 槽环形去重表中查重，命中返回 `replay_rejected`）与 RFC3339Nano `timestamp`（与服务端时间偏差超过默认 ±30s `ClockSkew` 返回 `expired`）。
  - 校验通过后**先提交 `seq` 与 `id` 再执行 handler**，实现单连接 at-most-once。伪造会话、重放、跳号、过期、版本不符、畸形帧均返回对应结构化错误并关闭当前连接；未知动作（`unknown_action`）与动作级权限拒绝（`forbidden`）返回错误但保留当前健康会话。

### 5. 超时、资源上限与错误脱敏

- 握手超时 5s、连接空闲读超时 5m、单次动作执行超时 10s（超时返回 `request_timeout` 并取消传给 handler 的 `actionCtx`）。
- `readWithTimeout` 在超时/取消时关闭流并回收读 goroutine；Windows `pipeStream.Close` 先调 `CancelIoEx` 取消同步 IO、再 `DisconnectNamedPipe`（仅服务端句柄）并关闭句柄，避免 Windows 同步文件对象锁导致 `CloseHandle` 挂起。
- 并发连接上限默认 32：满额时立即向新连接发送 `rate_limited` 错误帧并关闭，不影响已建立的会话。
- `Serve` 的 context 取消会触发：取消根 context → 关闭监听器 → 关闭全部活跃流 → 等待所有连接 goroutine 退出后返回；管道名立即可被下一次启动重新绑定。
- handler 返回的非 `*ipc.Error` 普通错误统一映射为 `handler_error`（消息固定为 `"management action failed"`），防止内部路径、DPAPI 错误细节或密钥材料泄露；动作 panic 会被捕获并同样映射为脱敏内部错误。

### 6. 内建动作与后续管理动作约束

- 当前内建动作（均需先通过握手授权）：
  - `ping` → `{pong: true, server_time}`；
  - `host.info` → `{version, os, arch, service_mode, protocol_version, started_at, uptime_seconds}`（不含任何密钥、DPAPI 密文或 LiveKit Secret）。
- 后续管理动作通过 `RegisterAction(name, ActionSpec{Handler, RequireAdmin: true})` 注册；名称限 `1..64` 位小写字母、数字或 `._-`，重名、覆盖内建动作或 nil handler 会被拒绝。
- UI 与 CLI **不得**直接读取或解密服务端的 DPAPI 密钥文件。若未来需要返回 LiveKit 配置，应由服务端在受保护 IPC 内按最小必要原则生成短期凭据或脱敏视图，而非暴露主 Secret。

### 7. 非 Windows 开发替代方案

- Linux：使用 `0600` 权限的 Unix 域套接字，通过 `SO_PEERCRED` 核验对端 UID（`uid=0` 视为 `IsSystem`，与服务进程相同 `euid` 的开发用户视作开发环境管理员，其余 UID 拒绝）。若目标路径已存在 socket：先尝试 `net.DialTimeout("unix", ..., 300ms)` 探测是否有活跃监听——**有活跃监听则拒绝启动**（防止像 `unlink` 活跃套接字那样被同名抢占），仅在无活跃监听时才清理确认非符号链接的 socket 文件；普通文件一律拒绝覆盖。
- 其他非 Windows/非 Linux 系统：仅作开发回退的 `0600` Unix 套接字。
- 非 Windows 回退**仅供开发与 CI 单元测试**，不是生产安全等价物；ZFVoice 自托管生产主机仅支持 Windows。

## 用户权限与 UX 约束（必须知悉）

- 标准用户进程与 **UAC 非提权的管理员进程** 都无法打开该命名管道（内核返回 `ERROR_ACCESS_DENIED`）或完成握手。即使通过受限/降权手段构造句柄，令牌核验仍二次拒绝。
- 因此，Flutter 桌面管理界面若默认以普通权限启动，调用管理 IPC 会失败。当前阶段用户需“以管理员身份运行”管理客户端/CLI；后续若要支持非提权 UI 体验，应单独设计经审计的 UAC 提权提示或最小权限 broker，**不得**通过放宽管道 DACL（例如加入 `Everyone` 或普通 Users SID）来实现。
- CLI 只读状态查询：以管理员身份运行 `zfvoice-server.exe status`（可选 `-pipe <管道名>`），通过同一 IPC 协议调用 `host.info` 并以 JSON 输出。

## 验证证据与测试矩阵

- 协议与安全状态机测试（跨平台回环 TCP 适配器注入合成 `PeerIdentity`）：SYSTEM/提权管理员放行；普通用户、非提权管理员、零值 peer 拒绝；版本协商；seq 重放/跳号、ID 重用、跨连接盗用 session、过期/未来/畸形时间戳、未握手发请求、超长 ID；非 JSON、未知字段注入、拼接 JSON、0 长度与 64 MiB 伪造长度帧；慢速握手/空闲/handler 超时、并发上限隔离、内部错误脱敏、停机关闭全部流。
- Windows 原生真实 Named Pipe 测试：
  - `GetNamedSecurityInfo` 断言 `SE_DACL_PROTECTED` 且 DACL 恰为 SY 与 BA 两条允许 ACE；
  - 端到端握手与 `host.info`、内核观测到的 PID/UserSID/可执行路径与调用者一致；
  - `SECURITY_ANONYMOUS` 与 `SECURITY_IDENTIFICATION` 客户端握手均被 `forbidden` 拒绝且无法继续调用；
  - 子进程对自身令牌执行 `CreateRestrictedToken`（`LUA_TOKEN | DISABLE_MAX_PRIVILEGE` + 显式将 Administrators 设为 `SE_GROUP_USE_FOR_DENY_ONLY`）后模拟运行，连接管道被 Windows 内核直接以 `ERROR_ACCESS_DENIED` 拒绝；
  - 同名管道重复监听被拒绝（防抢占）；连续 8 轮“启动→连接调用→停止→同名管道立即重新绑定”无残留。
- `host` 与 `cmd/zfvoice-server` 集成测试：HTTP 健康检查与 IPC 并存、HTTP 无管理路由且拒绝非 GET、IPC 被占用时拒绝半启动、停机后端口与管道均释放、`runStatus` CLI 端到端读取 JSON。
- CI（`.github/workflows/go.yml`）：Ubuntu 执行 `go test -race -count=1 ./...`；Windows `windows-latest` 执行 `go test -count=1 ./...` 与 `go vet ./...`；Ubuntu 交叉编译 Windows AMD64。本机开发环境未安装 gcc/CGO，因此 `-race` 以 Ubuntu CI 结果为证据。

## 已知限制（不属于本决策已解决范围）

- Go 无法强制杀死不响应 `ctx` 取消的死循环 handler；超时后会关闭本次响应等待并回传超时错误，handler 自身必须遵守 `actionCtx`。当前内建动作均为瞬时只读操作。
- 进程内令牌核验不验证对端 exe 签名或哈希（`ImagePath` 仅作诊断展示）；授权边界基于内核 DACL 与令牌组成员/提权状态。对于同机已提权的恶意进程，其本就在同一管理员/SYSTEM 信任域内。
- 本决策接受时 A-02 尚未实现：LiveKit 进程/健康/公网可达/服务器注册状态不在 `host.info` 或 `/readyz` 中冒充呈现。后续已由 [ADR-0002](0002-host-livekit-status-api.md) 在受保护 IPC 上补齐五维状态动作，HTTP 边界仍保持不变。
