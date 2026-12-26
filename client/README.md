# ZFVoice Flutter 客户端

本目录包含面向 Windows 和 Android 的 Flutter 客户端源码。

## 当前状态（平台工程已生成 + v1 API 接入层 + 业务界面骨架）

- 工程配置与静态分析规则：`pubspec.yaml`、`analysis_options.yaml`、`.github/workflows/flutter.yml`（CI 固定 Flutter 3.24.5，运行 `flutter analyze` 与 `flutter test`）。
- 平台工程：`windows/`、`android/`（`flutter create --platforms=windows,android --project-name zfvoice_client --org com.zfvoice .`；应用显示名 ZFVoice；Android 主清单仅新增 `INTERNET` 权限；未添加签名密钥或额外权限）。
- `lib/core/`：配置常量、运行时注入（`--dart-define`）、脱敏错误模型、`Result` 类型与日志脱敏工具。
- `lib/features/host_status/`：严格镜像 `server/internal/hoststatus/types.go` 的 33 个五维状态 JSON 字段、状态枚举与不变量校验。
- `lib/features/local_management/`：受保护 IPC 的抽象接口与 `host.status` / `livekit.status` 请求模型；**不伪造已连接或模拟状态**。
- `lib/features/control_plane/`：v1 API 契约客户端接入层（零第三方依赖，HTTP 基于 `dart:io`）：
  - 契约常量/格式校验、全部请求与响应模型严格解析（未知字段忽略、未知枚举降级为 `unknown`）。
  - 可注入 `ApiTransport`（默认 `IoApiTransport`：拒绝重定向与无效证书、JSON 响应限 8 MiB、流式下载）、统一错误信封解析与 `ResponseMeta`。
  - 覆盖全部控制平面 56 个端点；内存 `SessionStore`（令牌不落盘、不写日志）。
  - 主机数据面 7 个端点：`HostDataClient` 与 `AttachmentUploader`（本地 SHA-256、分块、进度、断点续传、失败重试上限）。
  - `sha256.dart`：纯 Dart FIPS 180-4 SHA-256（支持流式与任意分片）。
- `lib/state/`：`AppSessionController`（登录/注册/退出/登录失效）与统一 `AsyncController`（`loading/ready/empty/error/unauthorized/rateLimited`），以及服务器、频道、聊天、附件、直播、资料控制器。
- `lib/ui/`：配置引导页、登录/注册页、响应式主界面（宽屏 `NavigationRail` + 内容区，窄屏 `NavigationBar`）、帮助页、独立设置页、服务器发现/创建、服务器详情与频道、频道聊天与附件、直播广场、个人资料；`placeholder_pages.dart` 保留未知路由占位页。
- `test/`：核心工具、五维状态模型/不变量、IPC 请求模型、契约一致性与 56 端点路由覆盖、错误信封、模型解析、数据面与上传器、SHA-256、控制器单元测试与 Widget 流程测试，共 315 项。

## 运行方式

必须通过 `--dart-define` 注入控制平面基址（源码中不硬编码任何服务器地址，未注入时显示配置引导页，不自动连接）：

```
flutter run --dart-define=ZFVOICE_API_BASE_URL=https://<你的控制平面域名>
```

本地开发可使用回环地址（仅回环允许 `http`）：`--dart-define=ZFVOICE_API_BASE_URL=http://127.0.0.1:8787`。
基址不得包含凭据、查询串或片段。

## 已实现的界面与交互（均为真实 API 调用，非静态假数据）

- 账户：登录、注册（含邀请码）、退出；401/`expired` 清会话并回登录页；错误展示 `ApiFailure.message`、请求 ID 与 429 `Retry-After` 秒数。OAuth 仅提供说明入口，**不发起任何登录**。
- 服务器：公开服务器发现（cursor 分页、加载更多、空态/错误态）、创建服务器（一次性主机注册令牌仅在创建后显示一次，客户端不保存）。
- 频道：列表、创建（名称/主题/可见性/密码/白名单）、加入（密码由服务端校验）、成员列表；频道菜单可进入设置页，编辑名称/主题/可见性/密码（新增、修改或清除）与白名单开关，白名单支持读取、添加、移除和覆盖保存，权限由控制平面校验并如实展示 `forbidden`。
- 成员管理：服务器详情右上角进入成员列表（cursor 分页），支持设为/取消管理员、禁言 10 分钟、解除禁言、永久封禁、解除封禁和踢出；服主行不显示操作菜单，所有操作由控制平面校验权限。
- 语音：加入/离开、阶段与重连提示、成员列表与说话高亮、麦克风开关、音频设置（麦克风/扬声器选择、降噪/回声消除/自动增益/高通滤波、刷新设备）；桌面端支持切换扬声器，移动端明确提示不支持。支持 PTT（默认 F8，可重新绑定，按住说话）、成员独立音量（0–200%，按成员持久化）、加入/离开提示音（可关闭）与本地设置持久化（应用支持目录 `voice_settings.json`）。
- 聊天：消息 cursor 分页、发送（显式 UUIDv7 幂等键；同一内容失败重试复用同一键）、删除；500 字符与单附件限制的前端提示。进入语音房间后，发送成功通过 LiveKit 数据通道广播 `chat.updated` 信号，接收端只据此拉取最新一页并按 messageId 去重合并，不信任数据通道正文。
- 附件：上传（`authorizeUpload` → `HostDataClient` → `AttachmentUploader`，`File.openRead` 流式分块、进度显示、5 GB 客户端校验）；**当前不支持中途取消，因此界面不提供取消按钮**。下载支持完整流式落盘（默认系统下载目录 `ZFVoice`，同名追加序号）、`.part` 断点续传、Range 起点校验与 SHA-256 完整性校验，失败自动删除临时文件；Range 预览前 1 KB 仍用于附件信息。下载地址缺失或不符合主机数据面形状（`.../v1/host/attachments/{id}`）时界面显示明确错误，不伪造下载成功。删除：`AttachmentsApi.getAttachmentAccess` 读取 `GET /v1/attachments/{id}` 响应头 `X-Attachment-Delete-Token`（仅上传者或服务器 `owner`/`admin` 会收到），再以 `Authorization: Bearer <delete token>` 直连主机 `DELETE /v1/host/attachments/{id}`；无删除令牌、令牌畸形或主机拒绝时如实报错并保留附件，成功后清空本地预览状态。删除令牌不写入日志、仅存于响应头 `onHeaders` 回调；角色降级后已签发令牌最多 5 分钟内仍有效。
- 直播：公开直播目录、详情、提交开播申请。
- 个人资料：查看与编辑（`If-Match` 版本；412 冲突提示并刷新为最新版本）；头像 URL 编辑；账户改密（当前密码、新密码长度与两次一致校验，成功后其他设备会话退出）。
- 帮助：主界面右上角 `?` 仅在点击后打开帮助页，不自动弹窗、不主动推送；内容覆盖账户、服务器/频道、语音、桌面屏幕共享、附件与常见问题。
- 设置：资料页「打开设置」进入独立设置页，可调整成员提示音、PTT 开关（默认 F8）与屏幕共享默认画质；修改串行写入 `voice_settings.json`，在下次加入语音房间时生效，并可跳转帮助页。输入/输出设备与采集处理仍需在语音房间内调整。

## 仍为占位 / 未实现

- 输入音量/VAD、屏幕共享系统音频与移动端共享；频道成员治理（封禁/禁言/角色）、频道白名单编辑、直播心跳/结束/观看；OAuth 登录与回调；未读提示与移动端聊天控制。
- 真实 Named Pipe IPC 客户端、UAC 提权交互、状态面板；持久化会话存储（当前为内存 `SessionStore`，已预留注入点）。
- 与真实控制平面/主机数据面的联调；旧版控件逐项对照与截图/交互验收。

Android 仅作为客户端平台。Windows 除客户端外，还将提供独立的 Go 服务管理能力。

## 环境要求与验证状态

- Flutter SDK 3.24.5（Dart 3.5.4）。
- 已在 Flutter 3.24.5 / Dart 3.5.4 下运行 `flutter pub get`、`flutter analyze`（No issues found）与 `flutter test`（315 项全部通过）。
- **Android**：`flutter build apk --debug` 已真实构建成功（`build/app/outputs/flutter-apk/app-debug.apk`）。构建需要 `ANDROID_HOME` 指向可用 SDK 且使用 JDK 17–20（默认 JDK 25 与 Gradle 8.3 不兼容会失败）。APK 尚未在真机或模拟器安装运行。
- **Windows**：`flutter build windows --debug` **未通过**。`flutter doctor -v` 报告 Visual Studio 生成工具 2022 安装不完整，缺少可用 C++ 工具链；未安装任何工具链，Windows 构建与平台 smoke 验证仍未完成。
- 构建产物不提交仓库；CI 状态以 GitHub Actions 实际结果为准。
