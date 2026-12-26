# ZFVoice

**一个从现有 ZFSN 项目中的 ZFVoice 实现演进而来的、独立发布的跨平台语音与社区应用。**

本仓库是新应用的独立开发与发布仓库，包含其源代码、文档、版本历史和正式发行版本。原有的 ZFSN 网站仍作为独立项目保留，并作为需要继承和保留功能的基准。

**当前状态：** 需求与架构基线已建立，已完成 Go 主机本机安全 IPC 与五维状态 API、跨平台 API 契约冻结、D1 数据模型/迁移、Cloudflare Worker 控制平面 56 个端点，以及 Flutter 客户端的契约接入与 LiveKit 语音房间层（加入许可 → 短期 Token → 媒体连接、成员状态、麦克风开关、输入/输出设备切换、降噪/回声消除/AGC/高通滤波、PTT、成员独立音量、加入/离开提示音与本地设置持久化、重连）；个人资料页已接入账户改密。真实 Cloudflare/主机端到端联调、输入音量/VAD、屏幕共享与真实主机安装验收仍在进行，尚无可供正式使用的生产版本。

## 项目目标

- 提供原生体验良好的 Windows 和 Android 客户端，并与现有 Web 客户端互通。
- 保留现有 ZFVoice 的功能，不得在迁移过程中擅自删减功能。
- 支持社区服主在自己的 Windows 电脑上部署和管理服务器。
- Web、Windows、Android 统一采用基于 LiveKit 的实时媒体架构。
- 与 ZFSN 分离，独立开发、版本管理和发布。

## 计划采用的技术

| 模块 | 技术 |
|---|---|
| Windows 和 Android 客户端 | Flutter |
| 自托管服务器控制服务 | Go |
| 实时音视频媒体 | LiveKit SFU |
| 账户、身份认证、服务器发现与控制面 | Cloudflare Workers + D1 |
| Web 端兼容 | 现有 Web 客户端，并迁移至统一的 LiveKit 媒体架构 |

Cloudflare 仅承担控制面职责，不作为实时媒体中继。网络条件允许时，客户端应直接连接服主的服务器进行实时媒体通信。

## 网络连接限制

当前设计采用 UDP 优先的连接方式，通过 ICE/STUN 进行网络发现，并提供 TCP 回退方案。**当前版本明确不包含 TURN。**

因此，在部分对称型 NAT、运营商级 NAT（CGNAT）或限制严格的防火墙网络环境中，客户端可能无法建立连接。仅依靠 STUN 和 TCP 回退，无法保证所有网络环境都能正常连通。

## 功能保留与迁移范围

迁移基线包括现有账户与第三方登录、语音处理和设备控制、按键通话（PTT）、文字聊天、文件传输（单个附件目标上限为 5 GB）、频道与成员权限、屏幕共享，以及管理和审核功能。

新产品还将支持跨服务器直播发现与多路直播同时观看。

详细内容请参阅：[开发规格说明](docs/DEVELOPMENT_SPEC.md)、[Agent 开发任务与执行指南](docs/AGENT_TASKS.md)、[目标架构](docs/ARCHITECTURE.md)、[迁移审计记录](docs/MIGRATION_AUDIT.md) 和 [LiveKit 自托管节点运行规范](docs/LIVEKIT_HOSTING.md)。

## 仓库结构

仓库从文档先行阶段进入了首轮代码骨架阶段。当前代码范围刻意保持精简，不把尚未实现的功能伪装成可用功能。

- `server/` —— Go 自托管主机服务，包含仅允许 SYSTEM/提权管理员访问的 Windows Named Pipe 认证管理 IPC、回环只读健康/就绪检查（`/healthz`、`/readyz`）、Windows Service 基础能力（事件日志、有上限的 SCM 恢复策略、有序停机、防火墙审计清单），以及 LiveKit v1.14.1 Windows AMD64 发行资产校验和安全解压安装器。管理 IPC 架构见 [ADR-0001](docs/architecture/decisions/0001-local-management-ipc.md)；五维主机与 LiveKit 状态契约见 [ADR-0002](docs/architecture/decisions/0002-host-livekit-status-api.md)；Windows 服务运行基础见 [ADR-0005](docs/architecture/decisions/0005-windows-service-runtime.md)。
- `client/` —— Flutter Windows / Android 客户端：已冻结五维状态模型、本地管理 IPC 抽象接口、v1 契约接入层（控制平面 56 端点、主机数据面 7 端点）与业务界面；`features/voice/` 使用官方 `livekit_client` 实现语音房间连接（加入许可 → 短期 Token → 媒体连接、成员/说话/网络质量事件、麦克风开关、设备枚举/切换、降噪与回声消除等采集处理、PTT、成员独立音量、加入/离开提示音、桌面屏幕共享（480p–4K 档位）与本地/远端预览、本地设置持久化、重连与失败分类），个人资料页支持修改密码与删除账户（用户名二次确认）；直播广场支持搜索/下拉刷新/详情/结束直播，并提供服主开播申请审批页（批准/拒绝带理由、分页）、频道聊天记录导出（Markdown/JSON）；`flutter analyze` 无问题、359 项测试通过；主题模式/强调色/减少动画、自定义图片与 GIF 背景、OAuth 手动回调与桌面端浏览器跳转已接入，输入音量/VAD、视频背景、屏幕共享系统音频与 Windows 构建仍未完成。
- `control-plane/` —— Cloudflare Workers + D1 控制平面：`migrations/` 为版本化 D1 迁移（`0001`–`0005`）与 Python 迁移测试；`worker/` 为零依赖 Worker 实现（`src/` 路由、鉴权、OAuth（PKCE/state/nonce/关联确认）、限流、幂等、LiveKit 短期 Token、审计；`test/` 使用 Node 22 内置 `node:test` 与 `node:sqlite` 真实执行迁移，148 项通过）。尚未在真实 Cloudflare Workers/D1 部署验证，`/v1/host/*` 属服主 Go 主机数据平面。
- `docs/API_CONTRACT.md` 与 `docs/contracts/` —— 冻结的跨平台 API 契约（v1）及机器可读 OpenAPI / JSON Schema 与契约测试，见 [ADR-0003](docs/architecture/decisions/0003-api-contract.md)。
- `docs/DATA_MODEL.md` —— D1 / 服务器本地 / 文件存储的数据归属与字段映射设计，见 [ADR-0004](docs/architecture/decisions/0004-d1-data-model.md)。
- `docs/DEVELOPMENT_SPEC.md` —— 产品需求与验收标准。
- `docs/AGENT_TASKS.md` —— Agent 开发任务拆分、执行流程、测试标准和完成定义。
- `docs/ARCHITECTURE.md` —— 系统边界与模块通信方式。
- `docs/MIGRATION_AUDIT.md` —— 原项目代码审计与功能迁移追踪。
- `docs/LIVEKIT_HOSTING.md` —— LiveKit 版本、网络端口和自托管运行要求。

## 开发原则

1. 将现有 ZFSN 中的 ZFVoice 实现作为行为基准，替换功能前必须先完成审计。
2. 保持本仓库独立，不将 ZFSN 作为新软件的发布目标。
3. 制定明确的迁移与身份关联方案，妥善保留现有账户和数据。
4. 由服务端强制执行服务器级别的所有权与权限校验。
5. 明确说明无 TURN 网络架构的连接限制，不作无法兑现的全网络可用承诺。
6. 严禁将密钥、签名私钥或服务器私密凭据提交到仓库。

Go 服务可在 `server/` 目录执行 `go test ./...`；本机运行方式见 `server/README.md`。

Flutter 客户端在 `client/` 目录执行 `flutter pub get`、`flutter analyze`、`flutter test`。Android 构建需要 `ANDROID_HOME`（如 `C:\Android\sdk`）与 **JDK 17**：AGP 8.1.0 在 JDK 21 下 `jlink` 会因 `core-for-system-modules.jar` 报 `ModuleTarget is malformed`，JDK 25 与 Gradle 8.3 也不兼容；`flutter build apk --debug` 已用 JDK 17 构建成功。Windows 构建需要完整的 Visual Studio 2022 C++ 工具链，当前开发机尚未安装完成，构建未验证。语音层固定 `livekit_client 2.3.3` 与 `flutter_webrtc 0.12.5+hotfix.2`（兼容 Flutter 3.24 / Dart 3.5；更高版本要求 Dart 3.6+ 或使用 Flutter 3.27+ 的纹理接口）。
