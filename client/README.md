# ZFVoice Flutter 客户端

本目录包含面向 Windows 和 Android 的 Flutter 客户端源码。

## 当前状态

已建立 Flutter 应用基础界面，目前包括：

- 应用入口。
- Material 3 明暗主题定义。
- Widget 基础冒烟测试。

账户认证、服务器发现、频道、LiveKit 媒体、音频处理、聊天、附件和屏幕共享尚未实现。

Android 仅作为客户端平台。Windows 除客户端外，还将提供独立的 Go 服务管理能力。

## 环境要求

- Flutter SDK，Dart 版本 3.5 或更高。
- 在 Windows 上构建时启用 Windows 桌面支持。
- 构建 Android 版本需要 Android SDK 和对应工具链。

目前仍需通过 Flutter SDK 生成 Windows 和 Android 平台工程，并完成构建验证。本仓库当前开发环境没有 Flutter SDK，因此尚未声称 Flutter 构建成功。
