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
- 注：此为本轮（Flutter 3.24.5）产物记录；Flutter 3.50.3 + 新 UI 的重新出包结果见 6.1。

---

## 三、直播观众订阅根因（已修复并打通）

**失败环在站点 LiveKit 节点的 ICE 配置，不在观众侧、不在客户端。**

- 站点节点（`livekit.yaml`：`use_external_ip: true`，rtc tcp 7881，UDP 50000-50001）宣告公网候选 `115.48.146.200`；观众主播同处内网时 hairpin 受限，subscriber PeerConnection 建连超时（`bytesReceived=0`）。
- UDP 池 `50000-50001` 实际只用 50000 且路由器无转发；无 TURN 回退，只剩 TCP 7881 候选。
- 同代码在本地节点（`use_external_ip: false`）上观众 `TrackSubscribed` + 首帧渲染正常，证明客户端媒体链路可用。
- **修复（2027-01-01）**：站点 `D:\ZFSNwebsite\tools\livekit\livekit.yaml` 的 `rtc:` 改为 `tcp_port: 7881` + `udp_port: 50000` + `use_external_ip: true`（删掉 `port_range_start/end`）。`port_range` 语义是**每个参与者独占 2 个 UDP 端口**（publisher + subscriber），池子被主播占满后观众只能回落本机未映射的 TCP 7881；`rtc.udp_port` 才是所有参与者共享的 UDP mux 单端口，适配路由器只映射 UDP 50000 的现状。重启站点语音后端后日志显示 `rtc.portUDP: {"Start":50000,"End":0}`。
- 验证：诊断工具看到 subscriber 远端候选含 `182.116.112.90 50000 udp`，subscriber PC `Connected/Connected`，`framesDecoded=11 bytesReceived=143051 首帧=true`，`videoOk=true`。详见 6.2。
- 备注：站点目录不在本仓库，`livekit.yaml` 改动未入库（已备份 `livekit.yaml.bak-20270101`）；`voice-media-server.mjs` 的 `udpPorts()/udpRangeText()` 仍读 `port_range_*`，`doctor` 文案会显示 `50000-50099`，只是提示文案偏差、不影响实际端口。

---

## 四、遗留项

| 编号 | 内容 | 现状 |
| --- | --- | --- |
| L-1 | Windows 包体 94 MB | **已解决**：47.2 MB（29 文件） |
| L-3 | 直播观众端订阅 | **已打通**（同网段验证）：站点 LiveKit 节点改为 `rtc.udp_port: 50000` UDP mux，观众订阅 + 首帧成功（见第三节、6.2） |
| L-4 | B-4：旧 5 GB 分块附件通道去留 | 已按默认执行（聊天入口 8 MiB 拦截，通道代码保留不暴露入口）；用户未另行表态 |
| L-5 | B-6：多租户 `servers` 链路 | 已按默认执行（从客户端移除，站点未动）；用户未另行表态 |
| L-8 | 直播音频 E2E | **已验证**：修复诊断工具统计键冲突（`outbound-rtp:null` 撞键覆盖音频）后，raw 模式 主播 outbound 45,948 / 观众 inbound 23,596 字节；默认 3A 25,812 / 17,062 字节（见 6.2） |
| L-9 | 屏幕共享系统音频 | 仍不支持（当前固定 `flutter_webrtc 0.12.12+hotfix.1` 桌面 `GetDisplayMedia` 的 `audioTracks` 硬编码为空，探针三种写法均 0 音频轨），已置灰并更新证据注释；上游 1.8.0 已支持 loopback，但需 `livekit_client 2.16.x` 升级，留作独立任务 |
| L-10 | Android | **release 已签名出包**：89.3 MB（93,660,413 字节），v2 签名校验通过，产物 `dist\ZFVoice-Android-Release\ZFVoice-Android-release.apk`；真机安装与功能验证因本机无设备/无模拟器仍待完成（见 6.2） |
| L-11 | 登录/频道接口偶发 | 2026-12-31 复测时 `https://www.zfsnnb.dpdns.org/api/voice/channels` 出现一次 Empty reply（21 s 超时），客户端走本地缓存仍显示频道；2027-01-01 03:02 复测连续 3 次均 200（1.8–4.4 s），未复现，继续留意隧道稳定性 |

---

## 五、快速使用

```powershell
# Windows 从零构建（自动处理 ATL / WIL / 依赖符号链接 / 注入控制平面地址）
.\tools\windows-build.ps1 -ApiBaseUrl https://www.zfsnnb.dpdns.org

# Android debug APK
cd client
flutter config --android-sdk C:\Android\sdk --jdk-dir D:\Tools\jdk-17
flutter build apk --debug          # 产物 build\app\outputs\flutter-apk\app-debug.apk

# Android release APK（需先准备 client/android/key.properties + upload-keystore.jks，见 6.2；缺失时回退 debug 签名）
flutter build apk --release --no-pub   # 产物 build\app\outputs\flutter-apk\app-release.apk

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
| `abf0160` | S5 直播页 / S6 登录与预览页 FlClash 化换肤（业务逻辑不动） |
| `2d98956` | 设置页分组卡片改为 FlClash 式分组标题 + 圆角 20 卡片 |
| `efa1953` | S3 房间页 / S4 聊天页 FlClash 化换肤：房间主卡（频道名 + 大号在线数 + 语音/直播状态胶囊）、成员卡片网格、胶囊控制条；聊天页悬浮胶囊输入条 + 圆形发送按钮 + 附件卡片 + 自绘气泡（同人合并、连续圆角、系统消息胶囊）；`ZFMemberTile` 卡片化 |

- 验证（`efa1953` 之后复跑）：`flutter analyze` 0 issue；`flutter test` 305 全绿。
- Windows 包（Flutter 3.50.3，全量新 UI）：`tools\windows-build.ps1 -ApiBaseUrl https://zfvoice-control-plane.zfsn114514.workers.dev` 重建成功，`dist\ZFVoice-Windows-Cloud` **35 个文件 / 51.8 MB**（`flutter_webrtc` 升级到 0.12.12+hotfix.1 后于 2027-01-01 02:08 再次全量重出，见 6.1）。
- Android 包：见下方「6.1 Android 构建配置与重新出包」。
- 注：`prism_ui` / FlClash 为 GPL-3.0，按用户确认照搬其 UI 库。

### 6.1 Android 构建配置与重新出包

Flutter 3.50.3 对 Android 工具链有最低版本要求（Gradle ≥ 9.3.1、AGP ≥ 9.1.1、Kotlin ≥ 2.4.10），旧配置（Gradle 8.3 / AGP 8.1.0 / Kotlin 1.8.22）无法出包，故随本轮一并升级（提交 `4c274ea`）：

| 项 | 旧 | 新 |
| --- | --- | --- |
| Gradle wrapper | 8.3-all | **9.5.0-bin** |
| Android Gradle Plugin | 8.1.0 | **9.3.1** |
| Kotlin Gradle Plugin | 1.8.22 | **2.4.20** |
| Java / Kotlin 编译目标 | 1.8 | **17**（`app/build.gradle` 改 `kotlin { compilerOptions { jvmTarget = JVM_17 } }`） |
| 子项目 compileSdk | 各插件自带的 31/33 | 统一 **36**（`android/build.gradle` 的 `subprojects.afterEvaluate`） |
| `flutter_webrtc` | 0.12.5+hotfix.2 | **0.12.12+hotfix.1**（旧版使用 Flutter 3.50 已移除的 v1 嵌入 `PluginRegistry.Registrar`，编译失败；0.12.12 为仍满足 `livekit_client 2.3.3` 约束 `^0.12.5` 的最后一版） |
| `gradle.properties` | — | 追加 `android.builtInKotlin=false`、`android.newDsl=false`（Flutter migrator 自动写入） |

- 本机环境补齐：Android SDK platform 36、CMake 3.22.1、NDK 28.2.13676358（Flutter 3.50 模板要求的 `flutter.ndkVersion`）。
- 构建命令（`client/`）：`flutter build apk --debug --no-pub --suppress-analytics`（`JAVA_HOME=D:\Tools\jdk-17`）。
- 结果：`√ Built build\app\outputs\flutter-apk\app-debug.apk`（Gradle `assembleDebug` 耗时 103.1 s）。
- 产物：**198.3 MB（207,887,338 字节）**，时间戳 2027-01-01 00:29:09，SHA-256 `53E0EECB56BBAA372715A12D659F233D00906B8965BA467ABC9A8CF00E12275A`；已覆盖复制到 `dist\ZFVoice-Android-Debug\ZFVoice-Android-debug.apk`（旧包为 18:28:24 / 116.0 MB）。体积变大来自 Flutter 3.50 debug 引擎与新版 flutter_webrtc 原生库，debug 含四套 ABI 且未裁剪，**不代表 release 体积**。
- 升级 `flutter_webrtc` 后复跑：`flutter analyze` `No issues found!`；`flutter test` `+305: All tests passed!`。
- 注：本机 `dl.google.com` 不可达，构建时曾临时在项目 Gradle 文件中改用阿里云镜像，**镜像未提交**，仓库最终仍为官方 `google()/mavenCentral()` 配置。
- Windows 包已在 `flutter_webrtc` 升级后重新出包：
  - 首次重出失败的根因不是缺少 SDK，而是本机 `reg.exe` 被安全策略禁用，`vcvars64.bat` 无法通过注册表定位 Windows SDK 根目录，初始化后的 `INCLUDE` / `LIB` 只有 MSVC 路径（缺 `Windows Kits\10\Include\10.0.26100.0\{ucrt,um,shared,winrt}` 及对应 `Lib`），`cl` 因此报 `dxgi.h` / `assert.h` 找不到。
  - 修复 `tools\windows-build.ps1`：按文件系统探测完整 SDK（校验 `um\windows.h`、`shared\dxgi.h`、`ucrt\assert.h`、`Lib\<ver>\um\x64\dxgi.lib`），生成 `build\windows_ninja\vcvars-sdk.cmd` 包装 `vcvars64.bat`，仅当 `INCLUDE` 不含 `Windows Kits` 时补齐 SDK 头/库/工具路径；同时把产物同步前的清空改为 `Remove-Item -LiteralPath $target -Recurse -Force`（原 `Get-ChildItem | Remove-Item` 在管道输入受限的环境会参数绑定失败）。
  - 结果：`dist\ZFVoice-Windows-Cloud` **35 个文件 / 51.8 MB**（54,331,703 字节），文件时间 2027-01-01 02:07–02:08；`zfvoice_client.exe` SHA-256 `BFCF67AA6CBAE1A3DED9F65363ED438EB5312B4C5BEC31CAA7280201D0ADDAD6`；`flutter_webrtc_plugin.dll` 已按 0.12.12+hotfix.1 重新编译（`libwebrtc.dll` 17.59 MB 两个版本包内为同一文件，SHA-256 前 16 位 `07929CFF1E38B0EE` 一致）；`data\app.so`（9.39 MB，00:35:32）因 Dart 代码此后无改动被 `flutter_assemble` 判为 up-to-date。


### 6.2 历史遗留项收口（2027-01-01）

本轮处理第四节遗留项 L-3 / L-8 / L-9 / L-10，并更新诊断工具与文档。

**L-3 直播观众订阅（已打通）**

- 站点侧 `D://ZFSNwebsite//tools//livekit//livekit.yaml`：`rtc.port_range_start/end` → `rtc.udp_port: 50000`（UDP mux 单端口，所有参与者共享）；重启语音后端生效（日志 `rtc.portUDP: {"Start":50000,"End":0}`）。
- 诊断证据：subscriber 远端候选含 `182.116.112.90 50000 udp`；`subscriber PC Connected/Connected`；`framesDecoded=11 bytesReceived=143051 首帧=true`；`videoOk=true`。
- 站点文件改动不在本仓库（备份 `livekit.yaml.bak-20270101`）；`voice-media-server.mjs` 的 `doctor` 文案仍按 `port_range_*` 估算，属文案偏差、不影响实际端口。

**L-8 直播音频 E2E（已验证）**

- 根因：`client/tool/livekit_media_check.dart` 的 `_rtpStats()` 把 `v['trackId'] ?? v['id']` 当统计键，而原生层 `StatsReport.values` 只有 values 子表（`id` 在 `StatsReport.id`），所有 `outbound-rtp`/`inbound-rtp` 撞成 `outbound-rtp:null` / `inbound-rtp:null`，音频被视频条目覆盖，误报为「本地轨已建立但 outbound bytesSent=0」。
- 修复：键改为 `'${report.type}:${report.id}'`；新增 `ZF_AUDIO_DEVICE_ID`（指定采集设备）与 `ZF_AUDIO_DSP=raw`（关闭 3A）以便虚拟端点回环验证；音频判定收紧为「本地轨已建立 + 主播 outbound bytesSent>0 + 观众 inbound 音频 bytesReceived>0」。
- 证据（`tmp/live-verify-0101/result-audio3.txt`，THS-319 回环 + 440Hz 测试音 + raw）：`outbound-rtp:OT01A… kind: audio bytesSent=45948 packetsSent=382`；观众 `inbound-rtp:IT01A… kind: audio bytesReceived=23596 packetsReceived=195`；`结果: 全部步骤成功 | videoOk=true audioOk=true`。
- 默认 3A 配置（`tmp/live-verify-0101/result-audio4.txt`，不指定设备/不关 3A）：主播 outbound 25,812 字节，观众 inbound 17,062 字节，同样 `audioOk=true`。

**L-9 屏幕共享系统音频（证据更新，仍置灰）**

- 当前固定 `flutter_webrtc 0.12.12+hotfix.1`：`common/cpp/src/flutter_screen_capture.cc` 中 `params["audioTracks"] = EncodableList()` 硬编码空，桌面 `GetDisplayMedia` 不产出音频轨。
- 运行时探针（`ZF_PROBE_DISPLAY_AUDIO=1`，`tmp/live-verify-0101/result-audio5-probe.txt`）：`audio=loopback` / `audio=true` / `audio={echoCancellation:false,noiseSuppression:false}` 三种写法均 `audioTracks=0 videoTracks=1`。
- 上游 `flutter_webrtc 1.8.0` 已新增 WASAPI loopback 采集（`capture_audio` + `CreateAudioSource`），但 `livekit_client 2.3.3` 约束 `flutter_webrtc ^0.12.5`，要启用须整体升级 `livekit_client 2.16.x`（改用 livekit_ffi native assets 内核），风险大，留作独立升级任务。
- `client/lib/features/live/live_policy.dart` 仅更新证据注释，`systemAudioSupported = false` 不变，界面继续置灰并展示原因。

**L-10 Android release 签名与出包**

- 生成上传密钥库 `client/android/app/upload-keystore.jks`（alias `upload`，RSA 2048，有效期 10000 天，DN `CN=ZFVoice, OU=Mobile, O=ZFVoice, L=Unknown, ST=Unknown, C=CN`），`client/android/key.properties` 保存别名/口令；两者均被 `client/android/.gitignore` 忽略，**不入库**。
- `client/android/app/build.gradle` 新增 `signingConfigs.release`（读取 `key.properties`），`buildTypes.release` 在有 `key.properties` 时用 upload 签名、缺失时回退 `signingConfigs.debug`，保证无密钥环境仍可构建。
- 构建：`flutter build apk --release --no-pub`（`JAVA_HOME=D://Tools//jdk-17`，`assembleRelease` 149.2 s）→ `√ Built build\app\outputs\flutter-apk\app-release.apk (89.3MB)`。
- 产物：`dist\ZFVoice-Android-Release\ZFVoice-Android-release.apk`，**93,660,413 字节（89.3 MB）**，时间戳 2027-01-01 02:52，SHA-256 `d706920a80296d40ffe7a8049613b6235b585b1d27b17aea21813419d3fdad40`。
- 签名校验（`apksigner verify --verbose --print-certs`）：`Verifies`；v2 scheme `true`；signer DN `CN=ZFVoice, OU=Mobile, O=ZFVoice, L=Unknown, ST=Unknown, C=CN`；证书 SHA-256 `3dfe8c7c7ce960735a2ec3418ed1bdf019da277c655419d7099590ad8f218c90`。
- 包信息（`aapt2 dump badging`）：`com.zfvoice.zfvoice_client`，versionCode 1 / versionName 0.1.0，minSdk 24 / targetSdk 36，含 `arm64-v8a` / `armeabi-v7a` / `x86_64`，无 `application-debuggable`。
- 构建环境备注：
  - Gradle wrapper 因发行版缓存哈希目录变化重新下载 `gradle-9.5.0-bin.zip`（网速极慢），已把本机已解压的 Gradle 9.5.0 复制到新哈希目录复用。
  - 首次 release 编译在多个插件 `:…:compileReleaseKotlin` 报 `Could not close incremental caches`；临时在 `gradle.properties` 加 `kotlin.incremental=false` 并清理 `client/build/*/kotlin` 后构建通过（该临时改动已还原，未入库）。
  - `--no-pub` 不会按 release 模式重写 `GeneratedPluginRegistrant.java`（残留 dev 依赖 `integration_test`），临时去掉该注册项后 `compileReleaseJavaWithJavac` 通过；`GeneratedPluginRegistrant.java` 为生成文件且未入库，已还原。
- 未完成：**真机安装与功能验证**——本机 `adb devices` 无连接设备，且无 emulator 可执行文件 / AVD / system-images，无法在本机做真机安装与端到端功能验证，仍需在真机执行 `adb install -r dist\ZFVoice-Android-Release\ZFVoice-Android-release.apk` 后验证登录 / 频道 / 语音 / 直播 / 聊天。

**收尾状态**

- `client/tool/livekit_media_check.dart`（统计键修复 + 音频设备/raw 选项）与 `client/lib/features/live/live_policy.dart`（注释证据）改动后复跑：`flutter analyze` `No issues found!`；`flutter test` `+305: All tests passed!`。
- 诊断期间临时把 `client/windows/flutter/ephemeral/generated_config.cmake` 的 `FLUTTER_TARGET` 指向诊断入口、并替换了 `client/build/windows_ninja/runner/data/app.so`；收尾已还原为 `lib/main.dart` 与正式包 `app.so`（9,847,768 字节，取自 `dist\ZFVoice-Windows-Cloud\data\app.so`），临时脚本/结果均在 `tmp/`、`dist/`（已 gitignore）。

### 6.3 Windows 启动慢：窗口不再「隐身」（2027-01-01）

**现象**：冷启动时打开客户端很久才绘制出窗口，期间任务栏毫无踪影，无法判断程序是否已启动。

**根因**：runner 原策略是「Flutter 首帧渲染完成后才 `Show()` 窗口」（`flutter_window.cpp` 的 `SetNextFrameCallback`）。冷启动时 Defender 需实时扫描大体积 DLL（`flutter_windows.dll` 21 MB、`libwebrtc.dll` 18 MB 等）加上引擎初始化，这段数秒的窗口期里应用完全不可见；且窗口类 `hbrBackground = 0`，即使提前显示也会是白板。

**修复**（仅 runner 原生层，两处）：

- `flutter_window.cpp`：创建后立即 `Show()`，不再等首帧回调——进程启动即有任务栏图标与可见窗口，首帧完成后 Flutter 内容自然覆盖。
- `win32_window.cpp`：窗口类背景刷设为应用深色背景色 `RGB(0x0B, 0x0C, 0x10)`（对应 `lib/design/tokens.dart` 的 `bgDark`），启动窗口呈现为深色底而非白屏。

**注意**：runner 目录源码须保持纯 ASCII——MSVC 按 GBK(936) 解析非 ASCII 注释会报 C4819，`/WX` 下升级为 C2220 编译错误（本次构建曾因此失败）。

**验证**：`tools\windows-build.ps1` 重新出包成功（35 文件 / 51.8 MB，2027-01-01 09:49），暖启动实测进程启动到窗口标题出现 **1.13 秒**（旧逻辑同环境 1.43 秒）；冷启动收益更大——从「数秒完全无反馈」变为「立即出现深色启动窗」。Dart 层未改动，`main()` 本就立即 `runApp`。

### 6.4 宽屏主界面空白与设置弹层空卡片修复（2027-01-01）

**现象**（Windows 真实窗口首次目视验收发现）：窗口打开后只有顶部深色标题栏，主区域整块纯灰；点「我的 / 设置」弹出深色空卡片（只有标题）；标题栏「组件预览」页却正常。

**根因**：
- `PrismApp.localizationsDelegates` 只注册了 Material / Widgets 两个委托，缺 prism_ui 的 `UiLocalizations`。桌面窗口宽 ≥900 走 `NavigationSidebar`，`_SidebarPane` 调 `UiLocalizations.of(context).showLess`；release 下断言被剔除后空值抛错，侧栏 + 页面整棵子树被 ErrorWidget 顶成灰块。单测默认 800×600 走窄屏 `NavigationBar`，从不经过侧栏，所以此前 305 个用例全绿也未暴露。
- 同时缺 prism_ui 要求的 `ViewScope`（prism 的 Scaffold / Sheet / 滚动行为会读取）。
- `showZFSheet` 用 `SingleChildScrollView + Column` 包内容，而 `ProfilePane` 根节点是 `ListView`，无界高度触发布局异常 → 弹层只剩标题。

**修复**：
- 新增 `client/lib/app/ui_localizations.dart`：`ZfUiLocalizations` 实现 `UiLocalizations` 20 条文案（中文对齐 FlClash，其余语言回落英文）及其 `delegate`，注册进 `localizationsDelegates`。
- `PrismApp.builder` 外层包 `p.ViewScope(size, isMobile: width < 600)`。
- `ProfilePane` 新增 `embedded` 参数：嵌入弹层时 `shrinkWrap: true` + 禁止自滚，由 showZFSheet 的滚动容器负责滚动。
- 回归测试：`test/app/ui_localizations_test.dart`；`zfvoice_app_test.dart` 新增宽屏（1920×1080）用例，断言侧栏、频道页与设置弹层内容渲染且无异常。

**验证**：`flutter analyze` 0 issue；`flutter test` 307 全绿；`tools\windows-build.ps1` 重新出包（35 文件 / 51.8 MB，2027-01-01 10:02），实机目视 频道 / 房间 / 聊天 / 直播 / 我的 / 登录面板 / 我的-设置弹层 均正常渲染。

**遗留**：窗口仍保留 Windows 原生白色标题栏，与自绘 `ZFWindowBar` 形成双标题栏；去原生框需同时补最大化按钮与拖拽缩放，留作后续 UI 收口项。

### 6.5 全功能真连 E2E 与两处真实缺陷修复（2027-01-01）

对客户端全部功能做了一轮真连端到端测试（新增 `client/test/e2e/feature_e2e_test.dart`，15 项全部通过；全仓 `flutter test` 322 项全绿、`analyze` 0 issue）。测试通过本地全栈驱动客户端真实 API/WS 代码路径：镜像控制面（wrangler dev 8789）+ 站点 Worker（wrangler.local.toml 8788，本地 D1/KV/DO）+ 真实站点 LiveKit（`wss://voice.zfsnnb.dpdns.org`），两侧共享 `VOICE_TRUST_SECRET`/`VOICE_SYNC_SECRET`，经 `/__scheduled` 触发 reconcile 完成账号推送后验证跨服务互信。

**覆盖功能**：注册/登录/错误密码拒绝/游客登录/会话令牌跨服务校验/资料更新/引导数据/频道 CRUD 与私有口令进房（错误口令拒绝、正确口令拿到 LiveKit 地址与令牌）/聊天 WebSocket 全链路（hello、ping-pong、发言广播）/附件（8 MiB 客户端拦截、上传下载字节一致）/直播全流程（开播登记→主播令牌→心跳→观众令牌→目录→收播）/LiveKit 令牌补发（JWT room 与频道一致）/更新检查（无 release 优雅降级）。

**测试揪出并修复的缺陷**：

1. **站点：房间 WS 升级把声明对象当票据转发（线上级，`ZFSN` 仓库 3810a5e1）**。`src/index.js` 中 `verifyRoomTicket` 返回的是票据声明对象，原实现把该对象直接 set 回转发 URL，序列化成 `"[object Object]"`（15 字符）——凡客户端持**有效** join 票据建连聊天 WS 必然 401（1d34d0d4 引入，生产浏览器端聊天受影响）；只有票据无效走 Bearer 换签（返回字符串）才碰巧能连。修复为保留原始票据字符串、仅 Bearer 换签路径用新签字符串。已推送站点仓库，GitHub 自动构建部署。
2. **客户端 + 站点：自建 LiveKit 开播链路断裂**。`broadcast_controller` 调 `publishToken` 只传频道号不传 `serverId`（站点 404「自建服务器配置不存在」），且 `LiveCredentials.fromJson` 只读 `livekitUrl` 而站点返回字段名是 `url`（拿到令牌也拿不到连接地址）——此前 L-3/L-8 用诊断工具直连验证媒体面，未覆盖这条客户端路径。修复：站点 `rtc/livekit-token` 在 `serverId` 缺省时按 `channelId` 回查频道所属服务器；客户端 `fromJson` 兼容 `url` 别名（本仓库提交）。
3. **镜像控制面：guest 账号用户对象缺 `role`**。镜像 guest 账号 `platform_role='user'` 但 `is_guest=1`，`toUser` 未输出 role → 客户端 `AuthUser.isGuest` 永远为 false。修复为按 `is_guest` 归一输出 `role`（本仓库提交）。

**媒体面**：2027-01-01 02:07 的诊断（L-3/L-8）已验证 UDP mux 下观众订阅与音频 E2E（`videoOk=true audioOk=true`），本轮新增信令/令牌层客户端路径覆盖，LiveKit 服务未变更。

**E2E 复跑方式**：本地起镜像（`npx wrangler dev --local -c wrangler.local.toml --port 8789 --test-scheduled`，站点基址指向 `http://127.0.0.1:8788`）与站点（`npx wrangler dev --local -c wrangler.local.toml --port 8788`，需先按序应用 `schema/0*.sql` 到本地 D1、`config` 表写入 `voice:settings` 开启自建频道），然后 `flutter test test/e2e/feature_e2e_test.dart`（后端不可达时整组自动跳过，不影响 CI）。

### 6.6 登录不可用根治：/v1 反代 + 镜像 JWT 自动开户（2027-01-01）

**现象**：正式包里账号密码登录报「发生未知错误」，社交登录同样不可用。根因是**镜像控制平面域名被污染**：`zfvoice-control-plane.zfsn114514.workers.dev` 在用户网络下解析到假 IP（`face:b00c` 等），直连与本地代理均超时；自定义域名 `zfvoice-api.zfsnnb.dpdns.org` 一直未绑定（NXDOMAIN）。客户端登录请求 15 秒超时后落进兜底错误分支。站点本身完全正常（`/api/voice/config` 正常返回，三个社交登录 start 均 302 跳转正确）。

**修复（站点仓库 ZFSN `cc2450d0`，已自动部署）**：

1. **`/v1/*` 服务绑定反代**：`wrangler.toml` 新增 `[[services]] binding=CONTROL_PLANE → zfvoice-control-plane`（与站点同账号）；`src/index.js` 把 `/v1/*` 原样转发给镜像 Worker。客户端登录/注册/游客全部走 `https://www.zfsnnb.dpdns.org/v1/*`，不再依赖 workers.dev 的解析结果。
2. **镜像 JWT 自动开户**：`src/voice-trust.js` 的 `userFromTrustJwt` 在「JWT 合法但站点尚无该用户」时按 JWT 声明（sub/role/name/ep）即时开户（仅 user/guest，绝不授 admin；`INSERT OR IGNORE` 后回读；username 用 `m_<sub>` 占位，资料由后续对账 upsert 修正）。此前镜像新账号要等 reconcile（≤10 分钟）推给站点才能用，且依赖镜像侧同步密钥配置；现在登录立即可用。
3. **客户端兜底地址**：`zfvoice_app.dart` 未注入 `ZFVOICE_API_BASE_URL` 时的回退地址由 workers.dev 改为 `https://www.zfsnnb.dpdns.org`（`36d90fa`）。

**生产端到端验证（2027-01-01 11:18，全部走线上 `www.zfsnnb.dpdns.org`）**：镜像 `/v1/auth/guest` 201 签发互信 JWT → 站点 `/api/voice/bootstrap` 200（自动开户生效，读到 2 个频道）；注册 `diag_f115df` 201 → 密码登录 200 → bootstrap 200 → `/api/voice/me` 200（`username=m_01a2cf43…`，`displayName=诊断测试`）；错误密码 401 拒绝。

**重新出包**：Windows `dist\ZFVoice-Windows-Cloud`（35 文件 / 51.8 MB，`ZFVOICE_API_BASE_URL=https://www.zfsnnb.dpdns.org` 已注入，app.so 内已无 workers.dev 字符串）；Android release 重新构建（同注入值）。

**附注**：

- 社交登录在客户端内走站点回环链路（`/api/voice/social/*/start` → 平台授权 → 站点 callback 302 回环 `127.0.0.1:<port>/zfvoice/callback` → `/api/voice/social/exchange` 换互信 JWT），全程不经过镜像，站点侧本就可用；国内网络环境下 Google 授权页不可达、GitHub 时好时坏，Steam（OpenID，无需密钥）最稳。
- 生产镜像 Worker 版本落后于仓库（游客返回缺 `role` 字段，客户端解析为 unknown、无功能影响）；方便时在 `D:/ZF-voice/control-plane/worker` 执行 `npx wrangler deploy -c wrangler.prod.toml` 即可带上 toUser 修复与 OAuth 代码。
- `zfvoice-api.zfsnnb.dpdns.org` 自定义域名绑定不再是必需项（可选优化：直连镜像少一跳）。

### 6.7 语音优先布局重组（2027-01-01）

保留 prism_ui / FlClash 全部视觉令牌（配色、圆角、玻璃质感、导航组件），仅重组信息架构与交互路径，解决「点频道进房后界面仍停在列表」「语音控制条仅在房间页存在」「大号 Hero 卡与一整块低频设置挤占主舞台」三处结构性问题。

**主要区域划分**：

| 端 | 区域 | 内容 |
|---|---|---|
| 桌面 ≥900 | 一级导航（prism NavigationSidebar） | 收敛为 4 项：语音 / 聊天 / 直播 / 我的（原「频道」「房间」合并） |
| 桌面 ≥900 | 常驻频道栏（228px） | 搜索、创建、频道列表（在线数 / 私有锁 / 管理菜单），点选即进房并自动聚焦语音工作台 |
| 桌面 ≥900 | 语音工作台（主区） | 紧凑状态条 + 共享画面优先 + 成员网格 + 常驻主控 Dock |
| 桌面 ≥1340 | 可折叠上下文栏（320px） | 聊天 / 直播切换，与语音工作台并行，看消息不中断语音 |
| 移动 <900 | 顶部频道胶囊 + 底部 4 项导航 | 胶囊唤起底部频道抽屉；切到聊天/直播/我的时顶部常驻迷你语音条（静音 / 恢复 / 回语音 / 离开） |

**核心控件位置与操作路径**（语音语义映射：开麦/说话=录音，扬声器=播放，闭麦=暂停上行，离开=停止会话，共享=开始/停止共享）：

- 主控 Dock 常驻语音页底部，不随成员列表滚动：60px（移动端 64px）主说话键居左、扬声器 / 屏幕共享 / 语音设置齿轮居中、48px 红色离开键独立置右并与高频键拉开距离防误触。
- 进房开麦由原 5 步（频道 tab → 点频道 → 房间 tab → 找控制条 → 点麦克风）降为 2 步（点频道 → 点主说话键）；PTT 模式下桌面可按住绑定键（默认 F8），移动端点击切换开麦。
- 单人「只听此人」与音量滑块保留在成员卡并前移至首屏；设备选择、共享档位、降噪/回声/AGC、说话方式、提示音、自动回房、噪声门限等低频设置收进齿轮弹层（含 PTT 按键捕获）。

**验证**：`flutter analyze` 0 issue；`flutter test` 308 项全绿（含新增宽屏三区布局与移动端频道抽屉用例），15 项真连 E2E 因本地后端未启动按预期跳过。提交 `21a8550`。

### 6.8 本机后端连接慢根治：本机 LiveKit 短路 + 自动发现本机代理（2027-01-01）

**现象**：LiveKit、cloudflared 隧道都跑在本机，但点频道进房仍要等 10~20 秒甚至超时。

**根因（实测）**：后端进程确实在本机，客户端却没有直连它们——站点 Worker / D1 / DO 部署在 Cloudflare 边缘，LiveKit 信令地址是 `wss://voice.zfsnnb.dpdns.org:443`（cloudflared 隧道把请求先送到 Cloudflare 边缘再转回本机 7880），等于「出公网绕一圈回家」。国内直连 Cloudflare 边缘实测 `/api/voice/config` 7~12s、join 7.77s、第二次 TLS 握手超时；而 Dart 客户端默认只读进程环境变量的代理，双击 exe 时拿不到本机代理，直连时甚至卡住数分钟。对照数据：本机 `127.0.0.1:7880` WebSocket 握手仅 **24ms**，本机代理 `127.0.0.1:7890` 下 www/config 1.6~1.8s、voice 隧道 1.3s。

**修复（提交 `6b006cc`）**：

1. **本机 LiveKit 短路**（`features/room/local_livekit.dart`）：桌面端把站点签发的 LiveKit 令牌交给本机 `/rtc/validate` 验签，仅当返回 200（同一把 API Key 且房间/权限有效）才把 `wss://voice.zfsnnb.dpdns.org:443` 改写为 `ws://127.0.0.1:7880`。令牌内容不变，远端经隧道接入的成员仍与本机成员同房互通；验签失败、移动端或本机未装 LiveKit 时原样走站点下发地址。
2. **自动发现本机代理**（`core/local_network.dart`，`main.dart` 启动调用）：后台探测常见本机代理端口（7890 / 7897 / 10809 / 1080 / 2080 / 8888），用 HTTP CONNECT 验证确实可转发本站域名后启用；`127.0.0.1` / `localhost` 始终 DIRECT，不干扰本机短路；移动端不做端口探测。

**生产实测**：自动发现 `127.0.0.1:7890` → guest 登录 909ms、进房 join 1811ms（原 7.77s / 超时）、LiveKit 解析为 `ws://127.0.0.1:7880`（握手 24ms）。全仓 `flutter analyze` 0 issue、`flutter test` 311 项全绿。

### 6.9 登录后进房完全绕开 Cloudflare：本机回环令牌签发（2027-01-01）

6.8 只解决了「拿到令牌后语音直连本机」，加入频道取令牌仍要请求站点 `/api/voice/channels/:id/join`（Cloudflare 边缘）。本节把这一步也本地化，实现**登录后点频道全程零 Cloudflare 请求**。

**原理**：LiveKit 令牌是用本机 `server.json` 里的 API Key/Secret 做 HMAC-SHA256 签发的 JWT，签发不需要 Cloudflare。登录成功后客户端/网页已持有用户身份（id / 昵称 / 角色），直接向本机回环服务换取令牌即可加入房间。

**组成**：

1. **本机回环签发服务**（ZFSN `7daca002`）：`tools/livekit/local-token-server.mjs` 只监听 `127.0.0.1:7882`，读取 `server.json` 密钥，JWT claims 与站点 `livekitToken` 完全一致（`iss/sub/nbf/exp/name/video/metadata`）；`GET /health` 探测、`POST /token` 签发、`OPTIONS` + CORS 支持。配套 `local-token-start.cmd` 一键启动；`install-services.ps1` 新增 `ZFSN-LocalToken` 服务（依赖 `ZFSN-LiveKit`，开机自启）。密钥留在服务器配置文件，不进入客户端安装包。
2. **Flutter 客户端**（`local_room_api.dart` + `RoomController.join`）：公开频道优先探测本机 7882 并用登录身份换 `ws://127.0.0.1:7880` 与令牌，跳过 `_roomApi.join`；私有频道需站点校验口令仍走 `/join`；服务未启动或移动端自动回退。
3. **网页端 zF 语音**（`voice/voice.js`）：登录后公开频道优先向本机 7882 换凭据，跳过站点 `/join`，使用无操作房间占位避免任何 Cloudflare 请求；本机模式提示「本机直连模式（不经过 Cloudflare）」；私有频道/服务未启动/浏览器混合内容拦截时自动回退站点原链路。Chrome/Edge 对 `127.0.0.1` 的 localhost 例外允许 HTTPS 页面访问本机 HTTP 与 `ws://`。

**实测**：本机签发 → LiveKit WebSocket 握手 `HTTP/1.1 101` 用时 **19ms**，令牌 claims 与站点一致；CORS 预检 204、GET 200 正常。客户端 `flutter analyze` 0 issue、`flutter test` 313 项全绿。

**启动方式**：双击 `D:/ZFSNwebsite/tools/livekit/local-token-start.cmd`，或以管理员运行 `tools\services\install-services.ps1` 注册 `ZFSN-LocalToken` 服务开机自启。服务未运行时客户端与网页均自动回退 6.8 的站点链路，不影响使用。

### 6.10 M1 止血：本机签发安全加固与诚实降级（2027-01-01）

6.9 的 `/token` 只校验频道号格式和 `userId` 非空，身份/角色完全由请求体自称，且 `CORS=*`、`/health` 泄露 `apiKey`；同时本机模式跳过站点 `/join` 导致房间聊天、成员管理与权限校验不可用。本节做安全加固与诚实降级（补齐房间状态面留待 M2）。

**冻结契约**：站点签发 `localSession`（`iss="zfvoice-local"`、`scope="local-token"`、`sub/role/name/ep`、`exp≤12h`，与互信 JWT 共用 `VOICE_TRUST_SECRET` 但被 `verifyTrustJwt` 拒绝）；`/token` 请求体为 `{localSession, channelId}`；本机服务只信任验签 claims；`/health` 不返回 `apiKey`；私有频道、口令、账号级权限变更始终回退站点 `/join`。

**改动**：

1. 站点（ZFSN `e010a350`）：`src/voice-trust.js` 新增 `signLocalSessionJwt` / `verifyLocalSessionJwt`（双密钥轮换兼容）；`src/voice-auth.js` 的 `GET /api/voice/me` 已登录时附加 `localSession`。
2. 本机服务：`tools/livekit/local-token-server.mjs` 验签 `localSession` 后从 claims 取身份/角色，忽略请求体自称字段；CORS 白名单仅站点与 loopback Origin（其余 403）；`/health` 只回 `{ok, livekit, version}`；信任密钥按 `VOICE_TRUST_SECRET` → `server.json` → `.dev.vars` 读取并热更新。`install-services.ps1` 为 `ZFSN-LocalToken` 从 `.dev.vars` 注入环境变量。
3. Flutter 客户端（ZF-voice `9585f51`）：`AuthSession.localSession` 仅存内存不落盘；`AuthApi.fetchLocalSession` 登录后后台拉取；`LocalRoomApi` 改传 `localSession` 并识别旧版 `/health`（含 `apiKey`）判定需升级；`RoomController` 暴露 `isLocalDirect / connectionNotice`，房间状态条明确显示「本机直连模式（不经过 Cloudflare）· 仅语音，聊天与成员管理暂不可用」或「本机服务未就绪/凭证无效 · 已降级站点链路」，不再静默回退。
4. 网页端：`voice/voice.js` 的 `tryLocalJoin` 通过 `ensureLocalSession()` 获取并携带凭证；本机模式禁用聊天输入与成员管理按钮并写明原因，站点链路回退时 toast 降级说明。

**验收**：`localSession` 可被 `verifyLocalSessionJwt` 校验、被 `verifyTrustJwt` 拒绝；互信 JWT 被 `verifyLocalSessionJwt` 拒绝；篡改/过期/错密钥均 403；无凭证、自称 `userId=attacker & role=admin` 均 403，合法 `localSession` + 伪造身份签出的 JWT 仍为真实 `sub/role`；恶意 Origin 预检与 GET 均 403，站点 Origin 204/200 且回显白名单；`/health` 无 `apiKey`；LiveKit WS 握手 101；`npm run voice:test:trust` 7/7 通过；`flutter analyze` 0 issue、`flutter test` 317 全绿（含新增 5 例 `local_room_api_test.dart` 与 1 例 `auth_controller_test.dart`）。

**遗留**：

- **生产密钥同步（端到端必需）**：生产站点 `VOICE_TRUST_SECRET` 保存在 Cloudflare Dashboard，与本机 `.dev.vars` 中的本地联调密钥不同；生产 `/api/voice/me` 已能签发 `localSession`，但本机 7882 验签会返回 403。需在 Cloudflare Dashboard → zfsn Worker → Settings → Variables and Secrets 复制生产 `VOICE_TRUST_SECRET` 到本机 `.dev.vars`（或给 `ZFSN-LocalToken` 设置同名环境变量）并重启 7882 后，生产端到端才通。长期更安全的做法是改用独立的 `VOICE_LOCAL_SECRET`，避免本机服务持有可伪造站点互信 JWT 的密钥。
- `ZFSN-LocalToken` 开机自启仍需用户以管理员运行 `install-services.ps1` 注册（当前 7882 为临时进程，重启后会自动降级站点链路）。
- 本机模式聊天与成员管理暂不可用（M2 解决）；本机签发凭证最长 12 小时，期间账号权限变更不会即时反映到本机签发的 JWT。
- 手动 `wrangler deploy` 因 OAuth token 于 2026-12-26 过期且刷新服务器不可达而失败；生产更新由 GitHub 推送后 Cloudflare Workers Builds 自动完成（已确认 `voice/voice.js` 与 `/api/voice/me` 上线）。
