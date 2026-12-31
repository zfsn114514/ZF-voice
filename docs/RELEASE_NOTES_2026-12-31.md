# ZFVoice 发布说明 — 2026-12-31（P0–P3 收尾轮）

本文件记录 `docs/RELEASE_NOTES_2026-12-27.md` 之后的第二轮收尾改动、验证证据与遗留项。
契约基准：`docs/LOCAL_CLIENT_SPEC.md`（v1，FR-01..15 / AC-01..25）。

---

## 一句话结论

Windows 包体 **94.0 → 47.2 MB（29 个文件）**，达到 spec 预算（≤ 60 MB）；
视频背景改走系统 Media Foundation（`video_player_win`），真机截图验证**有画面且在播放**，
并修掉了「背景层被不透明 Scaffold 完全遮住」的旧缺陷；`flutter analyze` 0 告警、`flutter test` 305 全绿；
**直播观众订阅仍未打通**——根因已锁定在站点 LiveKit 节点的 ICE 配置（非客户端缺陷）；
Android debug APK 已构建出包（见 2.5），未做真机安装验证。

---

## 一、自 12-27 之后的提交

| 提交 | 内容 |
| --- | --- |
| `4b089f1` | 直播：摄像头不可用自动降级屏幕共享并提示、发布源切换、3 例单测；锁定订阅根因见第三节 |
| `fe7bffc` | 观看端 PiP 小窗（`live_pip_controller` + `live_pip_overlay`，6 例单测）；系统音频能力诚实置灰；移除多租户 servers 链路（B-4 / B-6 默认执行） |
| `89f87db` | 视频背景 media_kit → `video_player` / `video_player_win`（包体 94.0 → 47.2 MB）；修复背景层被 AppShell 不透明 Scaffold 遮挡；构建脚本 WIL 补丁通用化 |

### 1.1 直播（P0）

- 对照实验（同一套客户端代码）：
  - 本地 LiveKit 节点（7980，`use_external_ip: false`）→ 主播 `tracks=2, is_publisher=true`，观众 `TrackSubscribed` 齐全、`framesDecoded=7`，首帧渲染正常；
  - 站点节点（7880，`use_external_ip: true`）→ 主播同样 `tracks=2`（推翻上一轮「主播没落轨」的判断），但观众 subscriber PC 卡在 `Checking` 直到 `MediaConnectException: Timed out waiting for PeerConnection`，`bytesReceived=0`。
- 根因：站点节点宣告公网候选 `115.48.146.200`，同内网 hairpin 受限；UDP 池 `50000-50001`（end 开区间，实际只用 50000）无转发；无 TURN 回退；观众侧远端候选只剩 TCP 7881。**客户端代码无缺陷**。
- 已落地：摄像头不可用自动降级屏幕共享 + 明确提示、发布源切换、3 例降级单测。
- 诚实标注：**音频 E2E 未验证通过**——本机麦克风全是虚拟端点（Pico / Virtual Desktop / THS-319），本地轨 `enabled=true/muted=false` 但出站 `bytesSent=0`、观众 `audioBytesReceived=0`，需真实声卡复测。

### 1.2 屏幕共享（P1）

- **系统音频：不支持，已置灰**。原生证据：`flutter_webrtc 0.12.5+hotfix.2` 的 `flutter_screen_capture.cc` 第 218 行把 `audioTracks` 硬编码为空列表；`LivePolicy.systemAudioSupported=false` 并写明原因，不假装支持。
- PiP：`live_pip_controller`（状态机 / 边界夹紧 / 会话持有）+ `live_pip_overlay`（根 Stack 常驻浮层，复用 `VideoTrackRenderer`，可拖动 / 还原 / 关闭），路由切换不销毁会话；6 例单测通过。

### 1.3 B-4 / B-6（按默认执行并记录）

- 聊天附件维持 8 MiB 拦截；5 GB 分块通道代码与测试保留、入口全部摘除并注释恢复方式。
- 多租户 `servers` 链路从导航与深链移除，删除旧 `lib/ui/`、`features/servers/`、旧 state 控制器共 31 个 lib 文件 + 25 个测试文件；`docs/LOCAL_CLIENT_SPEC.md` 附录 B 已标注「已按默认执行（2026-12-27）」。站点未动。

### 1.4 包体（P2）与视频背景修复

- `media_kit` / `media_kit_video` / `media_kit_libs_windows_video` → `video_player 2.9.1` + `video_player_win 3.3.2`（Windows 走系统 Media Foundation，不再捆绑 libmpv / ANGLE）；`main.dart` 去掉 `MediaKit.ensureInitialized()`。
- `background_video.dart` 重写为 `VideoPlayerController.file`（循环、静音、暂停恢复、初始化失败回退静态图）；`video_background.dart` 透传图片兜底。
- **修复 bug**：根 Stack 底部补主题纯色底（`ColoredBox`），`AppShell` 的 `Scaffold` 背景由不透明 `p.background` 改为 `Colors.transparent`。此前背景层被完全不透明的 Scaffold 整块盖住，视频/图片背景实际永远看不见。
- 构建脚本（`tools/windows-build.ps1`）：WIL 补丁通用化（`audioplayers_windows` + `video_player_win`）、`video_player_win` 预置 stamp 跳过运行时 nuget、install 前兜底创建 `build\native_assets\windows`。

### 1.5 Android（P3）

- `flutter config --android-sdk C:\Android\sdk --jdk-dir D:\Tools\jdk-17`
- `flutter build apk --debug` → 出包结果见 2.5。

---

## 二、验证证据（2026-12-31）

环境：Flutter 3.24.5 / Dart 3.5.4；Android SDK `C:\Android\sdk`（platforms 31/33/34、build-tools 33/34/36）；JDK `D:\Tools\jdk-17`。

| 检查项 | 结果 |
| --- | --- |
| `flutter analyze`（`client/`） | `No issues found! (ran in 16.4s)` |
| `flutter test`（`client/`） | `00:42 +305: All tests passed!` |
| Windows 包 | `dist\ZFVoice-Windows-Cloud`：**29 个文件 / 47.2 MB**（预算 ≤ 60 MB 达标） |
| 构建命令 | `tools\windows-build.ps1 -ApiBaseUrl https://zfvoice-control-plane.zfsn114514.workers.dev`，清空 `client\build` 后单命令重建成功 |
| 启动烟测 | `zfvoice_client.exe` 出窗，标题 `ZFVoice`，主界面渲染正常（频道栏显示缓存频道 ZFSN / 开黑频道1，聊天栏占位正常） |
| 视频背景验收 | `appearance_settings.json` 写入 `backgroundVideoPath=本地 mp4`（flower.mp4，opacity 0.8 / mask 0.2）→ 两次窗口截图间隔 2.5 秒：背景显示花朵画面且画面随时间变化（Media Foundation 解码播放成功）；验收后已恢复原设置 |
| Android | 见 2.5 |

备注：本轮某次冷启动观测到进程约 6 MB 停滞 ~60 秒后才初始化出窗（疑似 Windows Defender 扫描新 exe），随后一次启动 1 秒内出窗；应用本身无崩溃。

### 2.4 产物组成（前 6 大文件，修复前 → 修复后）

| 文件 | 旧包（media_kit） | 新包（video_player_win） |
| --- | --- | --- |
| `libwebrtc.dll` | 17.60 MB | 17.59 MB |
| `flutter_windows.dll` | 17.30 MB | 17.34 MB |
| `app.so` | 8.50 MB | 8.22 MB |
| `libmpv-2.dll` / `libGLESv2.dll` 等 | 28.40 + 7.10 + 4.70 MB | 已移除 |
| 合计 | 39 文件 / 94.0 MB | **29 文件 / 47.2 MB** |

### 2.5 Android APK

- 命令：`flutter build apk --debug`（先 `flutter config --android-sdk C:\Android\sdk --jdk-dir D:\Tools\jdk-17`）
- 结果：`√ Built build\app\outputs\flutter-apk\app-debug.apk`（Gradle `assembleDebug` 耗时 1333.1 s，首次构建含依赖下载/编译）
- 产物：**116.0 MB**（debug 包含 arm64-v8a / armeabi-v7a / x86 / x86_64 四套原生库且未裁剪，**不代表 release 体积**；spec 的 Android ≤ 40 MB 预算需在 release 包上另行验证）；已复制到 `dist\ZFVoice-Android-Debug\ZFVoice-Android-debug.apk`
- 未做：release 签名与构建、真机安装与功能验证

---

## 三、直播观众订阅根因（结论，未打通）

**失败环在站点 LiveKit 节点的 ICE 配置，不在观众侧、不在客户端。**

- 站点节点（`livekit.yaml`：`use_external_ip: true`，rtc tcp 7881，UDP 50000-50001）宣告公网候选 `115.48.146.200`；观众主播同处内网时 hairpin 受限，subscriber PeerConnection 建连超时（`bytesReceived=0`）。
- UDP 池 `50000-50001` 实际只用 50000 且路由器无转发；无 TURN 回退，只剩 TCP 7881 候选。
- 同代码在本地节点（`use_external_ip: false`）上观众 `TrackSubscribed` + 首帧渲染正常，证明客户端媒体链路可用。
- 修复方向（网站基础设施侧，未开始）：`livekit.yaml` 改 `use_external_ip: false` 或配置可用的 `node_ip`/端口转发，开放 UDP 50000 转发；或部署 TURN 回退。

---

## 四、遗留项

| 编号 | 内容 | 现状 |
| --- | --- | --- |
| L-1 | Windows 包体 94 MB | **已解决**：47.2 MB（29 文件） |
| L-3 | 直播观众端订阅 | 未打通；根因 = 站点 LiveKit 节点 ICE / UDP 转发（见第三节）。属网站基础设施改动，尚未开始 |
| L-4 | B-4：旧 5 GB 分块附件通道去留 | 已按默认执行（聊天入口 8 MiB 拦截，通道代码保留不暴露入口）；用户未另行表态 |
| L-5 | B-6：多租户 `servers` 链路 | 已按默认执行（从客户端移除，站点未动）；用户未另行表态 |
| L-8 | 直播音频 E2E | 未验证（本机无真实声卡 / 麦克风，均为虚拟端点） |
| L-9 | 屏幕共享系统音频 | 不支持（flutter_webrtc 0.12.5 限制），已置灰并说明 |
| L-10 | Android | 仅 debug APK；无 release 签名、无真机安装与功能验证 |
| L-11 | 登录/频道接口偶发 | 2026-12-31 复测时 `https://www.zfsnnb.dpdns.org/api/voice/channels` 出现一次 Empty reply（21 s 超时），客户端走本地缓存仍显示频道；需留意隧道稳定性 |

---

## 五、快速使用

```powershell
# Windows 从零构建（自动处理 ATL / WIL / 依赖符号链接 / 注入控制平面地址）
.\tools\windows-build.ps1 -ApiBaseUrl https://zfvoice-control-plane.zfsn114514.workers.dev

# Android debug APK
cd client
flutter config --android-sdk C:\Android\sdk --jdk-dir D:\Tools\jdk-17
flutter build apk --debug          # 产物 build\app\outputs\flutter-apk\app-debug.apk

# 产物
dist\ZFVoice-Windows-Cloud\zfvoice_client.exe
```

---

## 六、UI 重做轮（FlClash 风格 · 路线 B：直接依赖 prism_ui）

| 提交 | 内容 |
| --- | --- |
| `d94cdcc` | Flutter 3.24.5 → 3.50.3（Dart 3.14.3）；引入 `prism_ui`（FlClash 的 UI 库）+ `material_ui`；CI `flutter-version` 改 3.50.3 |
| `461c031` | S1/S2 第一版：`ZFTheme.prismScheme / prismTheme / materialFromPrism`、`ZFPalette` 由 prism 色板派生；`PrismApp` 外壳 + `NavigationSidebar` / `NavigationBar`；`ZFPrismGlyphs` |
| `d600fa4` | Windows 构建脚本适配 3.50：插件符号链接误报 errno 6 改用 `tools/fix_plugin_symlinks.dart` 补齐；脚本全流程跑通（34 文件 / 51.8 MB），exe 14 秒烟测存活 |
| `93caa99` | S1 组件换皮（圆角对齐 prism AppCorner、按钮/输入框胶囊化、频道条目主色选中态、36px 紧凑标题栏）+ S2 外观设置（种子色 / 4 档配色风格 / Liquid Glass / 主题模式）接入 prism 主题并持久化 |

- 验证：`flutter analyze` 0 issue；`flutter test` 305 全绿；Windows 包（Flutter 3.50.3）构建成功，`dist\ZFVoice-Windows-Cloud` 51.8 MB。
- 尚未完成：S3 频道/房间、S4 聊天、S5 直播、S6 设置/我的/登录页的 FlClash 化换肤（业务逻辑不动），以及 Android 包用 3.50.3 重出。
- 注：`prism_ui` / FlClash 为 GPL-3.0，按用户确认照搬其 UI 库。
