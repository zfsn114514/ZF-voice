# P1-A 系统音频 / P1-B 观看端 PiP / B-4 / B-6 跟进记录

- 日期：2026-12-27
- 仓库：`D:\ZF-voice`，分支 `main`
- 关联文档：`LIVE_SUBSCRIBE_INVESTIGATION.md`（P0 媒体面排查）、`LOCAL_CLIENT_SPEC.md`（附录 B 决策）
- 质量门禁：`flutter analyze` No issues found；`flutter test` **305 全部通过**；Release 包经 `tools/windows-build.ps1` 重建成功（39 文件，94.0 MB，`dist/ZFVoice-Windows-Cloud`）。
- 边界：站点 `D:\ZFSNwebsite` 未做任何改动；`tmp/`、`dist/` 仍 gitignore，无密钥/临时配置入库。

## 1. P1-A 桌面「共享系统音频」：结论 = 不支持（不假称）

### 1.1 结论

**Windows 桌面端不支持采集桌面系统音频（display audio / WASAPI loopback）。** 直播/屏幕共享 UI 中「共享系统音频」开关**置灰**，旁边写明原因；不提供可勾选的入口。本机麦克风为虚拟端点、出站 0 字节的问题与本项无关，不要混为一谈。

### 1.2 原始证据（原生源码，决定性）

依赖版本：`flutter_webrtc 0.12.5+hotfix.2`（`pubspec.yaml`），`livekit_client 2.3.3`。

1. 原生桌面采集实现
   `C:\Users\Administrator\AppData\Local\Pub\Cache\hosted\pub.dev\flutter_webrtc-0.12.5+hotfix.2\common\cpp\src\flutter_screen_capture.cc`
   - `GetDisplayMedia`（第 179 行起）只解析 `video` 约束（`deviceId`、`mandatory.frameRate`），**全程不读取 `audio` 约束**；
   - 第 218 行：`params[EncodableValue("audioTracks")] = EncodableValue(EncodableList());` —— `audioTracks` 被**硬编码为空列表**；
   - 同函数只创建 `RTCDesktopCapturer` → `RTCVideoSource` → `RTCVideoTrack`（第 240–271 行），**没有任何音频采集源 / 音频轨**，也未见 WASAPI loopback Capturer。
2. Dart 侧透传
   `...\lib\src\native\mediadevices_impl.dart` 第 53 行 `getDisplayMedia` 把 `audioTracks` 从原生回包读出；原生不产出音频轨时，Dart 侧拿到的就是空列表。
3. LiveKit 侧虽留有能力位，但被底层卡住
   `livekit_client-2.3.3\lib\src\participant\local.dart` 的 `setScreenShareEnabled(..., captureScreenAudio: true)` 与 `createScreenShareTracksWithAudio` 会把 `audio: captureScreenAudio` 传给原生；但桌面原生如上述不消费该参数。本客户端当前 `_publishScreen`（`live_media_session.dart` 第 258–275 行）也未开启 `captureScreenAudio`。

### 1.3 探针（可复跑）

诊断工具 `client/tool/livekit_media_check.dart` 新增 `_probeDisplayAudio()`：
- 先枚举桌面屏幕源；
- 依次用三种 audio 写法调用 `getDisplayMedia`：`'loopback'`、`true`、`{'echoCancellation': false, 'noiseSuppression': false}`；
- 记录返回流的 `audioTracks` 数量、每条音频轨 `label/enabled/muted/getSettings()`，随后停掉所有轨。
- 触发方式：环境变量 `ZF_PROBE_DISPLAY_AUDIO=1` 后按工具既有 AOT 流程运行。

> 本轮未在原生运行时复跑该探针：原生源码已硬编码空 `audioTracks`，运行结果可预期为 0 条音频轨。若后续升级 flutter_webrtc 版本，先跑该探针复核，再决定是否放开开关。

### 1.4 客户端落地

- `features/live/live_policy.dart`：新增 `LivePolicy.systemAudioSupported = false` 与 `systemAudioUnsupportedReason` 文案，能力位集中管理。
- `features/live/live_view.dart` 开播卡片：「共享系统音频」`ChoiceChip` 置灰（`onSelected: null`），旁边显示原因文案「当前桌面环境不支持采集系统音频：屏幕共享仅含画面，声音来自麦克风」。
- 剩余风险：Android 侧 MediaProjection 音频采集能力未在本常量覆盖范围内，未验证；若以后接入移动端，需单独探测。

## 2. P1-B 观看端 PiP 小窗

### 2.1 实现结构（应用内浮层，不做跨进程窗口）

- 控制器：`features/live/live_pip_controller.dart`
  - `LivePipController extends ChangeNotifier`，与路由解耦；持有 `LiveWatchSession`、直播信息、凭证、位置、可见态。
  - 方法：`enter(...)` 接管会话、`takeForRestore()` 取出快照并隐藏、`close()` 断开会话、`move(proposed, bounds)` 边界夹紧。
  - `miniSize = 320×180`；拖动坐标夹紧在窗口边界内，不允许拖出屏幕。
- 浮层：`features/live/live_pip_overlay.dart`
  - `LivePipOverlay` 挂在 `MaterialApp.builder` 的根 `Stack` 上，浮于所有路由内容之上；
  - 复用 `VoiceScreenView`（`VideoTrackRenderer`）渲染主播画面；
  - 三个动作：还原（`open_in_full`）、关闭（`close`）、标题栏拖动；
  - 注意：浮层在 Navigator 之上、没有 Overlay 祖先，按钮**不能用 `Tooltip`**（会抛 "No Overlay widget found"），改用 `semanticLabel`。
- 接线：`app/zfvoice_app.dart`
  - 持有 `LivePipController`，`MaterialApp.builder` 内常驻 `LivePipOverlay`；
  - `_restorePip()` 取回快照后重新压入 `LiveWatchPage` 并把既有会话交回页面；
  - `LiveView` 把控制器透传给观看页。
- 观看页：`features/live/live_view.dart`
  - `LiveWatchPage` 新增 `existingSession / existingCredentials / onEnterPip`；
  - AppBar 新增「小窗播放」按钮；进入小窗前置 `_handoffToPip` 标志，页面 `dispose` 时不再断开已交给小窗的会话；
  - 从小窗还原进入的页面复用既有会话，不重新取订阅令牌。

### 2.2 验收口径与测试覆盖

单测：`test/features/live/live_pip_controller_test.dart`（6 例）

状态机（纯 Dart）：
1. 弹出：可见、持有会话与标题；
2. 拖动：负坐标夹紧到 `(0,0)`，超边界夹紧到最大坐标，合法位置原样保留；
3. 还原：取出快照、隐藏、控制器不再持有会话；
4. 关闭：断开会话，会话状态置 `closed`；
5. 无会话时还原返回 `null`。

路由存活（widget 测试）：
6. `MaterialApp.builder` 内挂浮层；主页 → 压入 `/other` 路由后，小窗标题仍在、画面仍在播；点击关闭后浮层消失、控制器 `visible=false`。

### 2.3 剩余风险

- 小窗会话在应用退出时未由 `LivePipController.close()` 主动断开（进程退出兜底）；下次重启重新订阅即可。
- 还原流程依赖既有 `LiveWatchPage` 复用会话；若主播中途断流，小窗/页面按既有 `closed` 状态提示。
- 未在真机/Android 上做拖动手感与多窗口行为验证；本轮验证在 Windows 原生运行时 Release 包内编译通过。

## 3. B-4 聊天附件：8 MiB 拦截，5 GB 通道保留代码、摘除入口

### 3.1 做法

- 活跃聊天走 `features/chat/site_files_api.dart`，沿用 `AttachmentPolicy`（`core/config.dart` 的 `maxAttachmentBytes = 8 MiB`），本地超限直接拒绝、不发请求。
- 旧 5 GB 流式分块通道**代码与单测保留**：`state/attachment_controller.dart`、`features/control_plane/attachment_transfer.dart`、`attachments_api.dart`、`host_data_client.dart`、`sha256.dart`。
- `AttachmentController.upload` 的本地拦截从 `Contract.maxAttachmentBytes`（5 GB）与「5 GB 上限」文案改为 `AttachmentPolicy` 8 MiB 策略文案；代码内注释说明保留原因与恢复方式。
- 旧通道的唯一 UI 入口（`channel_page.dart`）已随 B-6 移除，当前客户端不再暴露任何大文件入口。

### 3.2 恢复方式

以后若做独立「文件」功能：重新挂载上传 UI，再放开 `AttachmentController` 的大小上限与控制平面契约即可；控制平面契约层（`features/control_plane/`）保持原样。

## 4. B-6 多租户 servers：页面/路由/导航/深链移除，死代码删除

### 4.1 判定

主产品入口 `app/zfvoice_app.dart` 本来就不引用旧链路；旧 `app.dart` 根路由与其整条 legacy 界面链在当前产品中不可达。按「死代码优先删除」处理。

### 4.2 删除的 lib 文件（31）

```
client/lib/app.dart
client/lib/ui/auth_page.dart
client/lib/ui/channel_page.dart
client/lib/ui/channel_settings_page.dart
client/lib/ui/guide_page.dart
client/lib/ui/help_page.dart
client/lib/ui/home_shell.dart
client/lib/ui/livestream_requests_page.dart
client/lib/ui/livestream_watch_page.dart
client/lib/ui/livestreams_page.dart
client/lib/ui/oauth_dialog.dart
client/lib/ui/oauth_identities_page.dart
client/lib/ui/placeholder_pages.dart
client/lib/ui/profile_page.dart
client/lib/ui/server_detail_page.dart
client/lib/ui/server_members_page.dart
client/lib/ui/servers_page.dart
client/lib/ui/sessions_page.dart
client/lib/ui/settings_page.dart
client/lib/ui/widgets/app_background.dart
client/lib/ui/widgets/async_section.dart
client/lib/ui/widgets/user_profile_dialog.dart
client/lib/ui/widgets/voice_room_panel.dart
client/lib/state/channels_controller.dart
client/lib/state/chat_controller.dart
client/lib/state/chat_unread_tracker.dart
client/lib/state/livestreams_controller.dart
client/lib/state/profile_controller.dart
client/lib/state/servers_controller.dart
client/lib/state/voice_room_controller.dart
client/lib/features/servers/recent_servers_store.dart
```

### 4.3 删除的测试文件（25）

```
client/test/features/servers/recent_servers_store_test.dart
client/test/state/channels_controller_test.dart
client/test/state/chat_controller_test.dart
client/test/state/chat_unread_tracker_test.dart
client/test/state/livestreams_controller_test.dart
client/test/state/profile_controller_test.dart
client/test/state/servers_controller_test.dart
client/test/state/voice_room_controller_test.dart
client/test/ui/app_background_test.dart
client/test/ui/auth_page_test.dart
client/test/ui/channel_settings_page_test.dart
client/test/ui/chat_export_test.dart
client/test/ui/chat_search_test.dart
client/test/ui/livestream_requests_page_test.dart
client/test/ui/livestream_watch_page_test.dart
client/test/ui/livestreams_page_test.dart
client/test/ui/oauth_dialog_test.dart
client/test/ui/oauth_identities_page_test.dart
client/test/ui/profile_page_test.dart
client/test/ui/recent_servers_test.dart
client/test/ui/server_detail_page_test.dart
client/test/ui/server_members_page_test.dart
client/test/ui/servers_page_test.dart
client/test/ui/sessions_page_test.dart
client/test/ui/settings_page_test.dart
client/test/ui/voice_room_panel_test.dart
```

### 4.4 保留项

- 活跃功能与控制器：`features/channels`、`features/chat`、`features/room`、`features/profile`、`features/live`、`features/voice` 全部不受影响。
- 控制平面契约层 `features/control_plane/`（客户端、模型、API 镜像、传输/校验工具）保留；其中 `servers_api.dart`、`livestreams_api.dart` 仍由 `api_client.dart` 聚合编译，未单独剥离。
- `state/app_session_controller.dart`、`state/async_controller.dart`、`state/attachment_controller.dart`、`state/appearance_controller.dart`、`state/view_status.dart` 保留。
- 站点侧未做任何改动。

## 5. 质量门禁与构建结果

- `flutter analyze`：No issues found。
- `flutter test`：**305 All tests passed**（基线 443 中含被删除 legacy 测试；新增 PiP 6 例）。
- `tools/windows-build.ps1`（Ninja 路线）：编译成功，`runner/zfvoice_client.exe` 产出，`dist/ZFVoice-Windows-Cloud` 同步 39 文件 / 94.0 MB；构建后 `FLUTTER_TARGET` 已还原为 `lib/main.dart`。
- 未执行 `git commit` / `git push`。
