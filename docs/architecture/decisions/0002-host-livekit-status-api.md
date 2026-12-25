# ADR-0002：主机与 LiveKit 状态通过受保护 IPC 按五个独立维度上报

- 状态：已接受（代码与自动化测试落地；真实 Windows 主机安装后服务联调与公网验收见任务 A-03）
- 关联任务：A-02（LiveKit 与主机状态 API）、A-01（IPC 认证基线）、B-03/C-01（控制平面注册，后续）
- 前置决策：[ADR-0001](0001-local-management-ipc.md)

## 背景

A-01 已将本机管理操作收敛到带严格 DACL 与令牌核验的 IPC，HTTP 只保留 `/healthz` 与 `/readyz`（`/readyz` 仅表示 Go 管理 API 存活），IPC 内建动作仅有 `ping` 与 `host.info`。但管理 UI 仍无法区分：

1. Go 管理 API 是否存活；
2. LiveKit 子进程是否在运行；
3. LiveKit 健康探测是否就绪；
4. 服务器是否已在 Cloudflare 控制平面完成注册；
5. 服务器的公网端点是否可达。

同时，原 `hostruntime.Run`（Windows 服务）在 `runLiveKit` 返回启动失败或重启次数耗尽错误时会直接取消整个服务上下文并退出，导致管理 API 在最需要诊断故障时也一并不可用；原 `Supervise` 只在启动时探测一次健康，运行期间健康变化不可见。

## 决策

### 1. 通道与权限边界不变

- HTTP 边界严格沿用 ADR-0001：仅 `GET /healthz`（服务/版本/UTC 时间）与 `GET /readyz`（固定 `{"ok":true,"ready":true}`，只代表 Go 管理 API 存活）。HTTP 不新增任何状态或管理路由，管理状态请求一律返回 404。
- 新增 IPC 动作（由 `server/internal/mgmtapi` 通过 `RegisterActions` 注册，注册失败则 `host.Run` 整体失败退出）：
  - `host.status`：返回完整五维 `StatusSnapshot`（`schema_version: 1`）。
  - `livekit.status`：只返回 `LiveKitStatus`（进程 + 健康子树）。
- 两个动作均设置 `RequireAdmin: true`：握手阶段默认 `LocalAdminPolicy` 已限制 LocalSystem 或已提权 Administrators，动作级 `RequireAdmin` 再做一层纵深防御。状态查询不接受业务参数（仅接受空、`null` 或 `{}`），额外字段返回 `bad_request` 且不关闭当前会话；执行受 IPC 单次请求超时（默认 10s）约束。

### 2. 五个独立维度，绝不互相冒充

`host.status` 响应结构（`server/internal/hoststatus/types.go`）：

```json
{
  "schema_version": 1,
  "timestamp": "2026-12-25T08:00:00.000000000Z",
  "management": {
    "ok": true,
    "state": "running",
    "version": "…",
    "service_mode": "windows-service",
    "protocol_version": 1,
    "uptime_seconds": 42
  },
  "livekit": {
    "managed": true,
    "process": {
      "state": "running",
      "running": true,
      "pid": 1234,
      "started_at": "…",
      "restart_count": 0,
      "max_restarts": 5
    },
    "health": {
      "state": "healthy",
      "ready": true,
      "last_checked_at": "…",
      "latency_ms": 3,
      "consecutive_failures": 0
    }
  },
  "registration": {
    "state": "unconfigured",
    "registered": false,
    "reason": "server registration on the control plane is not configured on this host"
  },
  "public_reachability": {
    "state": "unverified",
    "reachable": false,
    "reason": "no public endpoint is configured; public reachability has not been verified"
  }
}
```

一致性不变量由数据源与聚合器双重保证：

- `livekit.process.running == false` ⇒ `livekit.health.ready == false`（进程不在运行就不可能是健康就绪）。
- `livekit.managed == false` 表示当前进程不监管 LiveKit（如 console 模式直接跑 `host.Run` 或非 Windows 开发回退），此时 process 为 `stopped`、health 为 `unknown`，与「正在监管但进程失败」区分开。
- `registration.registered == true` ⇒ `registration.state == "registered"`；未配置控制平面客户端时明确返回 `unconfigured` 与可读原因，绝不伪造已注册或 `server_id`。
- `public_reachability.reachable == true` ⇒ `public_reachability.state == "reachable"`；未配置或未检查时为 `unverified`，绝不根据本地回环探测推断公网可达。

### 3. LiveKit 进程状态机与健康探测

进程状态（`process.state`）：
- `stopped`：尚未启动或随服务上下文取消而优雅停止（`running=false, pid=0`）。
- `starting`：子进程正在创建或刚创建、尚在等待启动就绪（`running` 以 OS 子进程实际存活为准）。
- `running`：子进程存活（`running=true`）。注意：**进程运行不代表健康就绪**，需同时看 `health`。
- `restarting`：进程退出或启动探测失败后，在有界退避等待下一次重启（`running=false, pid=0`），`restart_count` 记录当前不稳定窗口内的重启次数，存活超过 `StableAfter` 后清零。
- `failed`：启动失败不可恢复或重启次数预算耗尽，或外部安装/配置阶段失败（`running=false`），`last_error` 给出可读且截断（≤512 字符、去换行）的原因。

健康状态（`health.state`）：`unknown` / `checking` / `healthy` / `unhealthy` / `timeout`。

- 启动阶段沿用 `policy.Probe.WaitReady`：探测期间 health 为 `checking`；启动探测超时标记为 `timeout`（原因明确写超时），非超时失败标记为 `unhealthy`；随后按 `RestartPolicy` 有界退避重启，预算耗尽进入 `failed`。
- 进程运行期间按 `HealthInterval`（默认 5s，测试可调小）持续做周期健康检查，避免启动后健康状态永远停留在旧值。周期探测失败**不会**直接杀死进程或重置重启计数，而是如实上报 `unhealthy`/`timeout`、`ready=false` 和 `consecutive_failures`。周期探测随进程退出、重启切换或服务取消干净退出，不泄漏 goroutine。

### 4. 管理 API 与 LiveKit 故障解耦

`hostruntime` 通过统一编排函数 `runWithSupervisor` 同时运行受保护管理 API 与 LiveKit 监管器：

- LiveKit 下载/安装、凭据或配置写入、子进程启动失败，或 supervisor 因超过重启上限退出：记录到 `StatusTracker`（`process.state="failed"`）并记脱敏日志，**管理 API 继续存活**，管理 UI/CLI 仍能查询到 `management.ok=true` 与具体 LiveKit 失败原因。
- 管理 API 本身失败（如命名管道被抢占、监听器异常退出）：立即取消 LiveKit 上下文并等待其退出，绝不留下没有受保护管理通道的孤儿 LiveKit 进程（延续 ADR-0001 的 fail-closed 原则）。
- 父上下文取消（Windows Service 停止/关机）：同时取消管理 API 与 LiveKit，正常返回。

### 5. 可选公网可达探测与抗 SSRF 约束

- 默认不配置 `ZFVOICE_PUBLIC_URL` 时，公网可达保持 `unverified`。
- 配置 `ZFVOICE_PUBLIC_URL` 后，使用 `hoststatus.NewPublicChecker` 定期（由 `CachedPublicReachability` 缓存 15s + single-flight 合并并发刷新，避免 UI 轮询打爆外网请求）做公网探测，并落实 `MIGRATION_AUDIT.md` 16.2/16.5 的安全要求：
  - 仅允许 `https` scheme，拒绝 userinfo（`user:pass@`）、`localhost`/`.localhost`、非法端口；`Status.Target` 只展示 `https://host:port`，不回显 query 或凭据。
  - 解析目标域名的全部 IP，**任意一个**落入 loopback、RFC1918 私网、`169.254.0.0/16` 链路本地、`100.64.0.0/10` CGNAT、unspecified、multicast、IPv6 ULA `fc00::/7` 或 `fe80::/10` 等禁止网段即整体拒绝；IPv4-mapped IPv6 先归一化再判断（防 `::ffff:127.0.0.1` 绕过）。
  - 拨号使用已校验通过的 **pinned IP:port** 而非重新解析域名，防御 DNS Rebinding；TLS `ServerName` 使用原域名以正常校验证书。
  - **绝不跟随重定向**（`CheckRedirect` 返回 `http.ErrUseLastResponse`），防重定向跳板访问内网；超时默认 3s（上限 5s），响应体最多消费 4 KiB 后关闭。
  - 仅 HTTP 200–299 判定为 `reachable=true`，并在 `reason` 中明确说明：HTTPS/TCP 探测成功**不能证明 UDP 媒体端口在 NAT/防火墙后可达**（当前版本无 TURN）。
- 控制平面注册与心跳（`registration.state` 变为 `registered`）属于后续 B-03/C-01 范围；在此之前本接口诚实地报告 `unconfigured`。

### 6. CLI 与密钥安全

- `zfvoice-server.exe status [-pipe ...]`（管理员权限）：输出原有 `host.info` 顶层字段，并新增 `status` 字段承载完整五维快照；旧服务端不支持 `host.status` 时回退只输出 `host.info` 并附 `status_error` 说明。
- `zfvoice-server.exe status -livekit [-pipe ...]`：只输出 LiveKit 进程与健康子树。
- 状态结构体完全不包含字段级密钥：不返回 LiveKit API key/secret、DPAPI 密文、YAML 配置内容或 IPC session 令牌；错误字符串仅做状态/超时/HTTP 状态码级别摘要并截断。

## 验证证据与测试矩阵

- `server/internal/livekit`：使用跨平台 Go 测试 helper 子进程（Windows 与 Linux CI 均实际运行）覆盖状态转换、可执行文件缺失启动失败、崩溃后重启恢复、重启预算耗尽进入 `failed`、启动与周期健康探测超时、进程运行但健康返回非 200、ctx 取消后进入 `stopped` 且子进程退出。
- `server/internal/hoststatus`：聚合默认值与一致性不变量、并发 `RegistrationStore`、缓存 TTL 与并发 single-flight；公网检查器覆盖非法 scheme/userinfo/localhost 拒绝、各私网/回环/CGNAT/IPv6 网段（含 IPv4-mapped 与混合 DNS 结果）零拨号拦截、IP 固定拨号、不跟随 302 重定向、HTTP 200/503/超时分支。
- `server/internal/mgmtapi`：nil/重复注册拒绝、提权调用成功、绕过握手 Authorizer 后仍被 `RequireAdmin` 拦截且不误杀 session、畸形参数 `bad_request` 且会话可继续、慢 provider 触发 `request_timeout`、JSON 无敏感字段名。
- `server/internal/host` 与 `server/internal/hostruntime`、`cmd/zfvoice-server`：端到端验证状态仅通过受保护 IPC 返回而 HTTP 相关路径全部 404；LiveKit 启动失败时管理 API 仍存活并报告 `failed` 与可读错误；IPC 绑定失败时取消 LiveKit；CLI `status` 与 `status -livekit` 端到端 JSON 输出。
- CI（`.github/workflows/go.yml`）：Ubuntu `go test -race -count=1 ./...`、`go vet`、gofmt、Ubuntu 交叉编译 Windows AMD64，以及 `windows-latest` 原生 `go test -count=1 ./...` 与 `go vet`。

## 已知限制

- `registration` 真实对接 Cloudflare Worker 注册/心跳仍需 B-03 与 C-01；当前如实报告 `unconfigured`（或通过未来注入的 `RegistrationStore` 更新）。
- `public_reachability` 探测的是 TCP/HTTPS 入口响应，不能替代 UDP 媒体连通性测试；无 TURN 网络策略下对称 NAT/CGNAT 限制依然存在。
- 周期健康探测标记 `unhealthy` 时默认不主动重启 LiveKit（避免短暂抖动误杀正在服务的 SFU）；重启策略调整需结合真实主机稳定性验收另行评估。
- Flutter 管理界面调用本 IPC 的状态面板、非提权 UI 的提权 broker/UAC 交互、真实 Windows 干净主机安装/升级验收仍未在本任务完成（分别属后续 UI 任务与 A-03）。
