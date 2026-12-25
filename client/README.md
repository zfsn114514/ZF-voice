# ZFVoice Flutter 客户端

本目录包含面向 Windows 和 Android 的 Flutter 客户端源码。

## 当前状态（G-01 骨架 + v1 API 接入层）

已建立可维护的工程骨架、本地状态模型层与 v1 契约 API 客户端层：

- 工程配置与静态分析规则：`pubspec.yaml`、`analysis_options.yaml`、`.github/workflows/flutter.yml`（CI 固定 Flutter 3.24.5，运行 `flutter analyze` 与 `flutter test`）。
- `lib/core/`：配置常量、脱敏错误模型、`Result` 类型与日志脱敏工具。
- `lib/features/host_status/`：严格镜像 `server/internal/hoststatus/types.go` 的 33 个五维状态 JSON 字段、状态枚举与不变量校验（进程未运行则健康绝不就绪；注册未配置如实报告 `unconfigured`；公网默认 `unverified`）。
- `lib/features/local_management/`：受保护 IPC 的抽象接口与 `host.status` / `livekit.status` 请求模型，包含空参数与 `bad_request` 语义；**不伪造已连接或模拟状态**。
- `lib/features/control_plane/`：v1 API 契约客户端接入层（零第三方依赖，HTTP 基于 `dart:io`）：
  - 契约常量/格式校验（UUIDv7、RFC3339 UTC、SHA-256、MIME、HTTPS/WSS URL）、全部请求与响应模型严格解析（未知字段忽略、未知枚举降级为 `unknown`）。
  - 可注入 `ApiTransport`（默认 `IoApiTransport`：拒绝重定向与无效证书、JSON 响应限 8 MiB、流式下载）、统一错误信封解析（23 个规范错误码 + `requestId`/`details`/`Retry-After`，消息与 details 脱敏截断）与 `ResponseMeta`（限流头、`Idempotency-Replayed`）。
  - 自动附加 `Authorization`、`X-Protocol-Version: 1`、`X-Request-Id`（UUIDv7），按端点要求强制 `Idempotency-Key`；本地参数校验失败返回 `validation_error` 且不发送请求。
  - 覆盖已实现的全部控制平面 56 个端点：`auth`、`oauth`、`servers`、`channels`、`liveKit`、`chat`、`attachments`、`livestreams`、`profile`；内存 `SessionStore`（令牌不落盘、不写日志）。
  - 主机数据面 7 个端点：`HostDataClient`（上传会话创建/查询/中止/分块 PUT/完成/附件 Range 下载/删除）与 `AttachmentUploader`（本地 SHA-256、分块读取、进度回调、断点续传、失败重试上限）。
  - `sha256.dart`：纯 Dart FIPS 180-4 SHA-256（支持流式与任意分片）。
- `lib/app.dart`、`lib/main.dart`、`lib/ui/placeholder_pages.dart`：主题、路由与明确标注的占位页。
- `test/`：核心工具、五维状态模型/不变量、IPC 请求模型、契约一致性与 56 端点路由覆盖、错误信封、模型解析、数据面与上传器、SHA-256、Widget 冒烟测试，共 126 项。

**尚未实现：** 真实 Named Pipe 客户端、Windows UAC 提权交互/受限 broker、状态面板；账户、服务器、频道、聊天、附件、直播等业务 UI 与状态管理；真实服务联调与持久化会话存储；LiveKit 媒体与音频处理、屏幕共享；主机数据面带宽限制、下载授权凭据与真实 5 GB 端到端验收。占位页与接入层不代表对应界面功能已可用。

Android 仅作为客户端平台。Windows 除客户端外，还将提供独立的 Go 服务管理能力。

## 环境要求与验证状态

- Flutter SDK，Dart 版本 3.5 或更高。
- 在 Windows 上构建时启用 Windows 桌面支持；构建 Android 版本需要 Android SDK 和对应工具链。
- 已在 Flutter 3.24.5 / Dart 3.5.4 下运行 `flutter pub get`、`flutter analyze`（No issues found）与 `flutter test`（126 项全部通过）；CI `.github/workflows/flutter.yml` 固定同一版本。
- 仍需通过 Flutter SDK 生成 Windows 和 Android 平台工程，并完成构建与平台 smoke 验证；当前 `client/` 下尚无 `windows/`、`android/` 平台目录，未声称任何平台构建成功。
