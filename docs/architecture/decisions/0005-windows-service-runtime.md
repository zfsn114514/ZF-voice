# ADR-0005：Windows 服务运行基础（事件日志、SCM 恢复、有序停止与防火墙清单）

- 状态：已接受（Go 侧逻辑与自动化测试落地；真实 Windows 主机安装/升级回滚/端口转发验收仍属 A-03 未完成项）
- 关联任务：A-03（Windows 服务与 LiveKit 运行基础）
- 前置决策：[ADR-0001](0001-local-management-ipc.md)、[ADR-0002](0002-host-livekit-status-api.md)

## 背景

A-01/A-02 已冻结受保护 IPC、HTTP 只读边界与五维状态 JSON 契约。A-03 还需在不破坏这些契约的前提下补齐可工程化实现的 Windows 运行基础：事件日志、SCM 恢复策略、优雅停止顺序与防火墙最小权限规则模型。同时必须保持与 LiveKit 子进程监管恢复预算、安装包与真实主机验收之间的清晰边界。

## 决策

### 1. Windows Application 事件日志与严格脱敏

- 来源固定为 `ZFVoiceHost`（`servicecontrol.EventSource`），使用 `golang.org/x/sys/windows/svc/eventlog` 写入 Application 日志；支持 `EventInfo`、`EventWarning`、`EventError` 三个级别，事件 ID 限定在 1..1000（与 `InstallAsEventCreate` 兼容）。
- `Manage("install")` 尽力注册事件源，`Manage("uninstall")` 尽力移除；注册失败只降级诊断，不回滚服务安装。
- 写入通道只接受白名单结构化字段（`service`、`stage`、`reason`、`component`、`attempt`、`delay_ms`、`timeout_ms`、`reset_hours`、`max_retries` 等），原始 `error.Error()` 一律经 `ErrorCategory` 映射为固定分类，绝不进入事件日志。
- `Sanitize` 作为纵深防御：移除 URL/WSS、凭据与 Token 赋值、`Bearer` 值、用户配置目录路径、长高熵串和换行控制字符，并限制 512 字节。绝不写入密钥、Token、完整公网 URL 或用户数据。
- 非 Windows 平台 `WriteEvent` 为安全 no-op，不影响开发/CI 与现有测试。

### 2. SCM 恢复策略（与 LiveKit 监管预算解耦）

- `servicecontrol.RecoveryPolicy` 将首次重启延迟、上限延迟、增长因子、重置周期与最大连续失败次数配置化；支持 `ZFVOICE_SCM_RECOVERY_*` 环境变量覆盖，非法值在安装时快速失败。
- 所有字段有硬上限：单次延迟 `1s..10m`、重置周期 `1h..30d`、最大连续失败次数 `<=10`、因子 `<=5`；`Plan()` 的最后一个动作恒为 `NoAction`，避免无限重启风暴。
- 默认值保持原有已批准节奏：10s / 30s / 60s 后停止自动重启，24h 重置失败计数。
- **边界**：SCM 策略针对**整个 Go 服务进程**崩溃；`livekit.DefaultRestartPolicy`（5 次指数退避、2s..60s、5m 稳定窗口）针对**Go 服务内部的 LiveKit 子进程**。两者互不嵌套、互不覆盖，且各自有上限。

### 3. 有序优雅停止与如实状态

`hostruntime.RunShutdown` 明确顺序：

1. 停止管理 API：取消 HTTP/IPC 上下文，关闭监听器并等待全部活跃 IPC 会话退出（超时 12s）；
2. 停止 LiveKit：取消监管上下文并等待子进程退出（超时 15s）；
3. 超时后调用已注册的 `ProcessManager.Stop`（Windows Job Object 终止整个进程树，10s），再等待退出确认（3s）；
4. 服务退出，向 SCM 上报 `StopPending`（WaitHint 45s）并在失败时返回非零退出码。

- 即使步骤 1 超时也继续执行步骤 2，避免遗留孤儿 LiveKit 进程；每一步的失败或超时都会汇总到 `ShutdownReport.Err()` 并写入脱敏事件，**绝不把失败掩盖为成功**。
- 停止期间通过现有 `livekit.detail` 字段如实反映阶段（如“正在停止管理 API 与活跃 IPC 会话”），不改冻结的五维 JSON 字段；管理 IPC 仍在服务时 `management.state` 保持 `running`（管理 API 确实存活）。

### 4. 防火墙最小权限规则模型（仅审计）

- `hostruntime.DefaultFirewallManifest` 生成可审计的候选规则清单，包含用途、协议、端口范围、远端范围、说明、文档依据与验证标记；同时显式列出不开通项（回环 HTTP、Named Pipe IPC、TURN、HTTP 状态路由）。
- 校验与冲突检测覆盖：ID 唯一性、同协议同方向端口重叠、端口合法性、TURN 禁止、TCP 7880 明文 API 禁止公网开放、LiveKit 规则必须注明“需按实际版本工程验证”且 `ApplyAllowed=false`。
- LiveKit 端口引用 `docs/LIVEKIT_HOSTING.md` 的结论："配置值以 LiveKit 官方 v1.14.1 配置样例和自托管文档为准；实际生成配置前仍需在目标 Windows 主机上做端到端验证"，**不作为最终配置硬编码**。
- `ApplyFirewallRules` 明确拒绝执行，本任务**不修改本机任何系统防火墙**；实际规则应用与卸载回滚需结合版本验证和安装程序另行设计。

## 验证证据

- `servicecontrol`：事件日志脱敏/白名单/级别/错误传播、SCM 恢复策略默认值与上限、环境变量解析、计划边界、与 LiveKit 预算差异的纯逻辑单元测试。
- `hostruntime`：有序停止成功/API 超时/强制终止/强制终止失败/缺少强制停止钩子/策略上限、停止阶段状态不变式、防火墙清单校验与冲突检测、审计输出与拒绝应用测试。
- 命令：`gofmt`、`go vet ./...`、`go test -count=1 -skip '^TestWindowsPipeDACLEndpointSecurity$' ./...`、`GOOS=windows GOARCH=amd64 go build ./cmd/zfvoice-server`；本机因第三方安全策略向命名管道 DACL 注入额外 ACE 导致 `TestWindowsPipeDACLEndpointSecurity` 失败（基线 `a0352c1` 同样失败，未放宽该测试）；本机无 gcc，`go test -race` 未运行。

## 已知限制与未完成项

- 真实 Windows 主机安装、服务异常退出恢复、重启、停止、卸载、升级回滚、密钥 ACL 与端口转发验收仍属 A-03 未完成，不能用单元测试替代。
- 未实现 LiveKit 应用层优雅关闭；当前停止策略仍为通过 Job Object 强制终止进程树。
- 防火墙仅提供审计模型；实际规则生成、提权应用与回滚未实现。
- 真实 Windows Application 事件日志的写入仅在 Windows 原生 CI/真机环境中验证；本机单元测试通过注入事件写入器验证脱敏与级别映射，不直接改写系统事件日志。
