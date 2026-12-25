# ZFVoice Flutter 客户端

本目录包含面向 Windows 和 Android 的 Flutter 客户端源码。

## 当前状态（G-01 骨架阶段）

已建立可维护的工程骨架与已冻结契约的本地状态模型层：

- 工程配置与静态分析规则：`pubspec.yaml`、`analysis_options.yaml`、`.github/workflows/flutter.yml`（CI 固定 Flutter 3.24.5，运行 `flutter analyze` 与 `flutter test`）。
- `lib/core/`：配置常量、脱敏错误模型、`Result` 类型与日志脱敏工具。
- `lib/features/host_status/`：严格镜像 `server/internal/hoststatus/types.go` 的 33 个五维状态 JSON 字段、状态枚举与不变量校验（进程未运行则健康绝不就绪；注册未配置如实报告 `unconfigured`；公网默认 `unverified`）。
- `lib/features/local_management/`：受保护 IPC 的抽象接口与 `host.status` / `livekit.status` 请求模型，包含空参数与 `bad_request` 语义；**不伪造已连接或模拟状态**。
- `lib/app.dart`、`lib/main.dart`、`lib/ui/placeholder_pages.dart`：主题、路由与明确标注的占位页。
- `test/`：核心工具、五维状态模型/不变量、IPC 请求模型与 Widget 冒烟测试。

**尚未实现：** 真实 Named Pipe 客户端、Windows UAC 提权交互/受限 broker、状态面板、基于 B-01 契约的远端控制平面 API 客户端、账户认证、服务器发现、频道、LiveKit 媒体、音频处理、聊天、5 GB 附件和屏幕共享。占位页与抽象接口不代表对应功能已可用。

Android 仅作为客户端平台。Windows 除客户端外，还将提供独立的 Go 服务管理能力。

## 环境要求与验证状态

- Flutter SDK，Dart 版本 3.5 或更高。
- 在 Windows 上构建时启用 Windows 桌面支持；构建 Android 版本需要 Android SDK 和对应工具链。
- 仍需通过 Flutter SDK 生成 Windows 和 Android 平台工程，并完成构建验证。本仓库当前开发环境**没有 Flutter/Dart SDK**，因此尚未运行 `flutter pub get`、`flutter analyze`、`flutter test` 或任何构建，也未声称 Flutter 构建成功；目前仅完成 YAML 语法及 Dart 模型字段与 Go `json` tag 的静态一致性校验。
