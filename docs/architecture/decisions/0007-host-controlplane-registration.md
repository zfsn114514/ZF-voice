# ADR-0007：Go 主机的控制平面注册、心跳客户端与凭据持久化

- 状态：已接受（客户端包与主机运行时接线已实现；真实 Cloudflare Workers/D1 环境联调待验收）
- 关联任务：C-01（服务器注册与服主管理）、B-03/B-04（控制平面端点）
- 前置决策：[ADR-0001](0001-local-management-ipc.md)、[ADR-0002](0002-host-livekit-status-api.md)、[ADR-0003](0003-api-contract.md)
- 实现位置：`server/internal/controlplane/`、`server/internal/hostruntime/{registration.go,credentials_windows.go,credentials_other.go}`、`server/internal/secretstore/`、`server/internal/config/`、`server/internal/host/`、`server/internal/hostdata/`、`server/internal/filetransfer/`

## 背景

`docs/API_CONTRACT.md §2.3` 规定：所有者创建服务器后获得一次性 `enrollmentToken`，服主 Go 主机以 `EnrollmentBearer` 调用 `POST /v1/servers/register` 换取绑定 `serverId` 的 `hostToken`，随后周期调用 `POST /v1/servers/{serverId}/heartbeat` 报告在线与 LiveKit 健康；心跳过期后控制平面把服务器标记为 `offline`，恢复心跳后允许恢复上线。ADR-0002 的五维状态要求 `registration` 维度如实区分 `unconfigured | registering | registered | failed`，不得把本地存活当作已注册。

## 决策

### 1. 客户端包（`server/internal/controlplane`）

- 仅使用 Go 标准库；`Client` 实现 `Enroll` 与 `Heartbeat`，严格使用契约字段、`X-Protocol-Version: 1`、`Idempotency-Key`（注册必填，客户端生成 UUIDv7）、Bearer 头；解析契约错误信封为 `APIError{Status, Code, Message}`。
- 生产 `BaseURL` 只接受 `https://`；`http://` 仅在显式 `AllowInsecureLoopback`（仅回环地址）下用于测试。绝不跟随重定向（即使调用方注入 `http.Client` 也会替换 `CheckRedirect`），防止 `Authorization` 被转发到其他位置。
- 请求/响应体有大小上限（响应 1 MiB），错误与日志均经过脱敏：不包含 token、Authorization 头、请求体或原始响应体；服务端返回的错误消息会移除当前 Bearer 值、控制字符并截断到 512 字节。
- `Manager` 负责凭据优先级与生命周期：配置的 `ServerID+HostToken` → `CredentialStore` → 一次性 `EnrollmentToken`；都没有时保持 `unconfigured` 且不发起任何网络请求。
  - 注册前状态置 `registering`；成功后保存凭据并报告 `registered`。一次性注册令牌只允许有限次重试（默认 3、上限 5，仅传输错误/408/429/5xx），401/403/409/expired 等永久错误立即 `failed` 并停止，避免重复消费注册令牌。
  - 心跳首次立即执行，成功报告 `registered`；服务端 `nextHeartbeatSeconds` 被夹在 5..300 秒（默认 30 秒）。可重试失败报告 `failed`（绝不伪报 `registered`）并按带上限的指数退避加抖动重试；401/403/404/409/410 等永久拒绝报告 `failed` 并停止，等待新凭据。
  - 心跳串行执行，不重叠；`Run` 在上下文取消时返回 `nil`，不可恢复失败返回脱敏错误。默认 `HealthSource` 为空时 `livekitHealthy=false`，不虚报媒体健康。

### 2. 运行时接线（`hostruntime`）

- `runWithShutdown` 创建 `hoststatus.MemoryRegistrationStore` 并注入 `hoststatus.Aggregator`，使 `host.status` 的 `registration` 维度反映真实注册状态；未配置 `ZFVOICE_CONTROL_PLANE_URL` 时保持 `unconfigured` 且不启动网络循环。
- 配置了控制平面时启动 `Manager.Run(apiCtx)` 协程：注册/心跳失败只更新状态并记录脱敏日志，不终止管理 API 或 LiveKit；停机时随 API 上下文一并取消，关闭顺序保持先管理面后 LiveKit。
- 心跳健康来源接入 `livekit.StatusTracker` 的 `Health.Ready`；未知或未就绪一律上报 `livekitHealthy=false`。在线用户数与活跃房间数暂未接入（契约字段可选，省略）。
- 凭据持久化：
  - Windows 服务模式下使用 DPAPI 命名密文文件 `%ProgramData%\ZFVoice\Secrets\host-credentials.dpapi`（`secretstore.SaveNamed/LoadNamed`），目录 ACL 与 `livekit.dpapi` 相同（仅 SYSTEM/Administrators，受保护 DACL，原子替换）；文件内容为 `{serverId, hostToken, hostTokenExpiresAt}` 的 DPAPI 密文。
  - 控制台/开发模式与非 Windows 平台使用内存凭据存储（不持久化，重启后需要新的注册凭据或 `ZFVOICE_SERVER_ID`/`ZFVOICE_HOST_TOKEN`）。非 Windows 仅为开发环境，非生产等价物。
- 配置通过环境变量：`ZFVOICE_CONTROL_PLANE_URL`、`ZFVOICE_ENROLLMENT_TOKEN`、`ZFVOICE_LIVEKIT_URL`（wss://）、`ZFVOICE_PUBLIC_HOST`（可选）、`ZFVOICE_SERVER_ID`/`ZFVOICE_HOST_TOKEN`（预置凭据，可选）。`config.Load` 校验：控制平面 URL 必须是 https 源、不得带路径/查询/凭据；`ServerID` 与 `HostToken` 必须同时配置；预置注册设置必须提供控制平面 URL。

### 3. Host Token 滑动续期（控制平面侧配套）

Worker 注册时签发的 `hostToken` 初始有效期为 1 小时（`hostTokenExpiresAt`）。每次成功心跳在写入心跳的同一 `db.batch` 中把当前活跃令牌的 `expires_at` 顺延至 `now + 1h`（滑动续期，不重新签发或返回原始令牌）。主机持续心跳即可长期在线；离线超过 TTL 后令牌真实过期，需服主调用 `POST /v1/servers/{serverId}/rotate-host-token` 后更新主机凭据。

### 4. 与主机数据面（`/v1/host/*`）的联动

- `host.Run` 在 `ZFVOICE_DATA_LISTEN_ADDR` 非空时启动独立 HTTPS 数据面（TLS 1.2+，`server/internal/hostdata` + `filetransfer`，设计见 [ADR-0006](0006-host-file-transfer.md)）。启动前依次校验数据面配置（`Config.ValidateDataPlane`，与控制平面设置分离校验）、创建引擎、构造 handler 并加载 TLS 密钥对；任一步失败都在绑定任何监听前返回错误，不产生半启动状态。
- 数据面需要绑定 `serverId` 以校验 Worker 签发的上传令牌：优先使用显式 `ZFVOICE_SERVER_ID`，否则在服务模式下从已持久化的注册凭据（DPAPI `host-credentials`）读取；两者都没有时 `host.Run` 拒绝启动数据面并给出明确错误（不会以空 `serverId` 放行令牌）。
- 数据面使用独立的 `http.Server`（`ReadHeaderTimeout 10s`、`IdleTimeout 60s`，不设短读写总超时以允许大文件慢速传输），随 `host.Run` 上下文有序关闭并在宽限期后强制 `Close`，健康监听仍只提供 `/healthz`、`/readyz`。
- 数据面运行期间默认每 10 分钟（`host.WithDataPlaneCleanupInterval` 可覆盖）调用 `Engine.CleanupExpired` 清理过期上传会话的临时分块与暂存文件并释放配额；过期状态元数据保留以便查询返回 `expired`，清理协程随 `host.Run` 上下文退出后才返回。
- 附件下载/删除每次经注入的 `hostdata.AttachmentPolicy` 重新鉴权；默认 `nil` 策略 fail closed 返回 403（v1 契约未定义可本地验签的 download token）。

## 验证证据

- `server/internal/controlplane` 单元测试（`httptest`，无真实网络）：Enroll/Heartbeat 请求方法、路径、头与 JSON 字段、错误信封映射、超时、重定向拒绝、BaseURL 校验、心跳间隔夹取、状态机转换（unconfigured/registering/registered/failed）、凭据优先级与保存、注册失败不再重试、上下文取消、无重叠心跳、错误与日志不含 token。
- `server/internal/hostruntime`：`newRegistrationManager` 未配置返回 nil 且状态保持 `unconfigured`；非法控制平面 URL 被拒绝；有效 HTTPS 配置构造管理器且初始状态为 `unconfigured`；现有编排/停机测试全部通过（注册循环接入后 API 与 LiveKit 故障仍解耦）。
- `server/internal/secretstore`：命名密文路径校验测试（仅允许 `[a-z0-9_-]` 短名称，拒绝路径穿越/隐藏文件/超长名）。
- 运行命令（`server/`，Go 1.23.12 Windows AMD64）：`go test -count=1 ./...`、`go vet ./...`、`gofmt -l`；真实 Windows 服务 + DPAPI + Cloudflare D1 联调、host token 轮换流程仍待真机/真实环境验收。

## 已知限制与未完成项

- 未在真实 Cloudflare Workers/D1 环境或真实 DNS/TLS 控制平面上验证注册、心跳与 token 轮换；`wrangler.toml` 仍为模板。
- 主机端未实现自动 `rotate-host-token`（该端点要求服主 Session，主机无权调用）；离线超过令牌 TTL 后需要服主轮换并更新主机凭据（服务模式下重新部署配置/重新注册）。
- 在线用户数与活跃房间数未接入心跳；控制平面目前只持久化 `onlineUsers`。
- 控制台模式（非 Windows 服务）不持久化主机凭据；DPAPI 命名文件的实际 ACL/权限行为需在清洁 Windows 主机验收。
- `hoststatus` 的 `registration` 来自管理器状态存储；控制台模式的 `host.Run` 未启动注册循环（仅在 `hostruntime` 服务编排中接线）。
