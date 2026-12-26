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
- `client/` —— Flutter Windows / Android 客户端：已冻结五维状态模型、本地管理 IPC 抽象接口、v1 契约接入层（控制平面 56 端点、主机数据面 7 端点）与业务界面；`features/voice/` 使用官方 `livekit_client` 实现语音房间连接（加入许可 → 短期 Token → 媒体连接、成员/说话/网络质量事件、麦克风开关、设备枚举/切换、降噪与回声消除等采集处理、PTT、成员独立音量、加入/离开提示音、桌面屏幕共享（480p–4K 档位）与本地/远端预览、本地设置持久化、重连与失败分类），个人资料页支持修改密码与删除账户（用户名二次确认）；直播广场支持搜索/下拉刷新/详情/结束直播，并提供服主开播申请审批页（批准/拒绝带理由、分页）、频道聊天记录导出（Markdown/JSON）；`flutter analyze` 无问题、361 项测试通过；主题模式/强调色/减少动画、自定义图片与 GIF 背景、OAuth 手动回调与桌面端浏览器跳转已接入，输入音量/VAD、视频背景、屏幕共享系统音频与 Windows 构建仍未完成。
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

Flutter 客户端在 `client/` 目录执行 `flutter pub get`、`flutter analyze`、`flutter test`。Android 构建需要 `ANDROID_HOME`（如 `C:\Android\sdk`）与 **JDK 17**：AGP 8.1.0 在 JDK 21 下 `jlink` 会因 `core-for-system-modules.jar` 报 `ModuleTarget is malformed`，JDK 25 与 Gradle 8.3 也不兼容；`flutter build apk --debug` 已用 JDK 17 构建成功。Windows 构建需要完整的 Visual Studio 2022 C++ 工具链（BuildTools 的「使用 C++ 的桌面开发」+ CMake 组件）。

本机已验证的 Windows Release 构建方式（VS 生成器在本机会卡在 MSBuild 的 tracker/link 环节，改用 Ninja）：

```powershell
# 1) 先生成 Flutter 引擎与 AOT 产物（Ninja 不会自动串行等待 flutter_windows.dll.lib）
cmake -S client\windows -B client\build\windows_ninja -G Ninja -DCMAKE_BUILD_TYPE=Release `
  -DCMAKE_MAKE_PROGRAM="<VS BuildTools>\Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja\ninja.exe" `
  -DCMAKE_CXX_COMPILER=cl -DCMAKE_C_COMPILER=cl   # 需先 call vcvars64.bat
cmake --build client\build\windows_ninja --target flutter_assemble
# 2) 编译并安装到 client\build\windows_ninja\runner
cmake --build client\build\windows_ninja --target install -- -j 8
```

已知两个 Ninja 兼容性修正（仓库与 pub 缓存各一处）：`client/windows/CMakeLists.txt` 的 `/wd"4100"` 已改为 `/wd4100`；`audioplayers_windows` 插件的 `windows/CMakeLists.txt` 把 WIL 的 `Microsoft.Windows.ImplementationLibrary.targets` 改为 include 目录（原文件备份在 `dist/patches/`）。

以上步骤已封装为 `tools/windows-build.ps1`（会自动重建插件符号链接、修正 WIL 依赖、按需注入控制平面地址）：

```powershell
.\tools\windows-build.ps1                                                    # 无地址版（启动显示引导页）
.\tools\windows-build.ps1 -ApiBaseUrl http://127.0.0.1:8791                  # 指向本地控制平面的联调版
.\tools\windows-build.ps1 -ApiBaseUrl https://voice-api.example.com          # 指向已部署的控制平面
```

Flutter SDK 固定在本机 `D:\Tools\flutter`（3.24.5 / Dart 3.5.4）。

### 本地控制平面联调（不依赖 Cloudflare 账号）

```powershell
cd control-plane\worker
npx wrangler@4 d1 migrations apply zfvoice-control-plane-local --local -c wrangler.local.toml
npx wrangler@4 dev --port 8791 --ip 127.0.0.1 -c wrangler.local.toml
```

`wrangler.local.toml` 与 `.dev.vars` 均为本机联调专用、已被 `.gitignore` 忽略；本地 D1 数据在 `control-plane\worker\.wrangler\state\`。客户端用上面的 `-ApiBaseUrl http://127.0.0.1:8791` 构建后即可注册/登录（回环地址允许 http）。语音层固定 `livekit_client 2.3.3` 与 `flutter_webrtc 0.12.5+hotfix.2`（兼容 Flutter 3.24 / Dart 3.5；更高版本要求 Dart 3.6+ 或使用 Flutter 3.27+ 的纹理接口）。

### 生产部署（Cloudflare，已完成）

线上控制平面：`https://zfvoice-control-plane.zfsn114514.workers.dev`（Worker 名 `zfvoice-control-plane`，D1 库同名，区域 APAC，cron `*/10 * * * *`）。

```powershell
cd control-plane\worker
npx wrangler@4 d1 migrations apply zfvoice-control-plane --remote -c wrangler.prod.toml
npx wrangler@4 secret put LIVEKIT_API_KEY   -c wrangler.prod.toml   # 需与自托管 LiveKit 的 key 一致
npx wrangler@4 secret put LIVEKIT_API_SECRET -c wrangler.prod.toml
npx wrangler@4 secret put UPLOAD_TOKEN_SECRET -c wrangler.prod.toml
npx wrangler@4 deploy -c wrangler.prod.toml
```

发布包：`.\tools\windows-build.ps1 -ApiBaseUrl https://zfvoice-control-plane.zfsn114514.workers.dev`，产物复制 `client\build\windows_ninja\runner` → `dist\ZFVoice-Windows-Cloud\`，双击 `zfvoice_client.exe` 直接是登录页。

待办：① 自托管 LiveKit 主机与上面的 `LIVEKIT_API_KEY/SECRET` 对齐后才能真正进房；② OAuth 登录需在 Google/GitHub/Steam 注册应用并填 `OAUTH_ALLOWED_REDIRECT_URIS`；③ 若要自定义域名，需把域名接入 Cloudflare DNS 后再绑 Worker 路由。

### 账号体系：与网页 ZF 语音同源（已完成一次性迁移）

两边共用同一批账号，但**数据库是分开的**：网页 ZF 语音在 `zfsn-db` 的 `voice_users`，新应用在 `zfvoice-control-plane` 的 `accounts`。已用仓库自带的迁移工具把旧账号一次性搬过来：

```powershell
# 1) 导出旧库与新库（只读）
npx wrangler@4 d1 export zfsn-db --remote -c wrangler.prod.toml --output dist\migration\legacy-site.sql
npx wrangler@4 d1 export zfvoice-control-plane --remote -c wrangler.prod.toml --output dist\migration\target-cloud.sql
# 2) 用 SQL 重建为本地 SQLite（node:sqlite 的 exec 可直接执行导出的脚本）
# 3) 迁移（先 --dry-run 看报告，再正式执行）
node control-plane\tools\legacy-account-migration.mjs --legacy dist\migration\legacy.db --target dist\migration\target.db --dry-run
node control-plane\tools\legacy-account-migration.mjs --legacy dist\migration\legacy.db --target dist\migration\target.db
# 4) 把 accounts / oauth_identities 生成为 INSERT 语句，再写回线上
npx wrangler@4 d1 execute zfvoice-control-plane --remote -c wrangler.prod.toml --file dist\migration\import-cloud.sql
```

- 旧库 27 条 `voice_users`：5 个真实账号（`111`、`aaa`、`admin`、`jumpsh`、`zfsn`）已迁移，22 个游客账号按设计跳过。
- 密码沿用旧 PBKDF2-HMAC-SHA512 记录（`pbkdf2-sha512$<iter>$<saltHex>$<hashHex>`），`accounts.js` 验证通过后自动升级为 `pbkdf2-sha256`；已用线上临时账号实测登录 200 且哈希被升级。
- 旧会话不迁移：网页 Cookie 里的 token 与客户端 token 格式不同，直接重新登录即可。
- 注意：迁移是单向快照。之后网页端改密码、新注册**不会**同步到新库；要做到真正单一账号源，需要把控制平面的身份层改成直接读 `voice_users`（较大改造）。

### 媒体节点：复用网站已在跑的 LiveKit

新应用不额外装一套 LiveKit，直接复用网站 ZF 语音那套：

- 节点：`D:\ZFSNwebsite\tools\livekit\livekit-server.exe`（v1.14.1，API 7880、RTC TCP 7881、UDP 50000）
- 入口：`wss://voice.zfsnnb.dpdns.org`（Cloudflare Tunnel `zf-voice`）
- Worker 的 `LIVEKIT_API_KEY/SECRET` 已改成与该节点 `livekit.yaml` 一致；实测 Worker 签发的 join token 在 `/rtc/validate` 返回 200。

### 主机接入（一条命令）

```powershell
.\tools\host-setup.ps1 -Username <你的账号> -InstallService
```

脚本会登录、创建（或复用）服务器、把 `livekitUrl` 指到媒体节点、建默认频道「大厅」，然后以 LocalSystem 安装 `ZFVoiceHost` 服务并写入注册环境变量：

| 服务环境变量 | 值 |
| --- | --- |
| `ZFVOICE_CONTROL_PLANE_URL` | `https://zfvoice-control-plane.zfsn114514.workers.dev` |
| `ZFVOICE_ENROLLMENT_TOKEN` | 创建服务器时返回的一次性令牌 |
| `ZFVOICE_LIVEKIT_URL` | `wss://voice.zfsnnb.dpdns.org` |
| `ZFVOICE_LIVEKIT_EXTERNAL` | `1`（本机不再自建 LiveKit，避免与 7880 冲突） |

`ZFVOICE_LIVEKIT_EXTERNAL=1` 是本次新增的能力：跳过分发 LiveKit 子进程，只做注册、心跳与文件数据面。主机状态里 `livekit.managed=false`、`registration.state=registered` 即为正常。
