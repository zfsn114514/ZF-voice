# ZFVoice 发布说明 — 2026-12-27

本文件记录本轮（M0 地基 + 客户端 M1–M6 重做后的收尾轮）的改动、验证证据与遗留项。
契约基准：`docs/LOCAL_CLIENT_SPEC.md`（v1，FR-01..15 / AC-01..25 / 2.3 认证 / 2.8 API）。

---

## 一句话结论

Windows 客户端已可「清空 build 后一条命令」从零重建并通过烟测（38 文件 / 94.0 MB），
`flutter analyze` 0 告警、`flutter test` 440 全绿、镜像 Worker `node --test` 217 全绿；
**直播观众端订阅仍未打通**，根因落在发布端媒体平面（服务端 participant 的 `tracks=[]`），
不是观众 token / autoSubscribe / 事件时序问题。

---

## 一、本轮改动

### 1. 构建可复现（核心）

| 文件 | 改动 |
| --- | --- |
| `tools/windows-build.ps1` | 重写为 8 步幂等流水线（见下），一条命令完成 VS 工具链检查 → 依赖预置 → 配置 → 编译 → 同步 `dist` |
| `tools/host-setup.ps1` | 保留本机服务/环境初始化脚本，随本轮一起入库 |
| `.gitignore` | 新增 `dist/`、`__pycache__/`、`*.pyc`、`.workbuddy/`、`.dev.vars`、`.wrangler/`、`wrangler.local.toml`、`wrangler.prod.toml` |
| `README.md` | 补充 Windows Ninja 构建章节、`tools/windows-build.ps1` 用法、本地控制平面联调步骤、两处 Ninja 兼容修正说明 |
| `client/windows/CMakeLists.txt` | `/wd"4100"` → `/wd4100`（Ninja 下引号会原样传给 cl，导致编译失败） |

`tools/windows-build.ps1` 的 8 步：

1. **VS C++ 工具链 + ATL 检测**：探测 `VC\Tools\MSVC\*\atlmfc\include\atlstr.h`，缺失时用 `vs_installer modify --add Microsoft.VisualStudio.Component.VC.ATL --quiet --norestart` 静默补齐（需管理员）。
2. `flutter pub get`。
3. 重建 `windows/flutter/ephemeral/.plugin_symlinks`。
4. **media_kit 原生依赖预置**：从插件 CMakeLists 解析 `LIBMPV` / `ANGLE` 的文件名、URL、MD5；下载按 curl+代理 → curl 直连 → `Invoke-WebRequest` 顺序重试，**逐个 MD5 校验**；缺失才解压（`cmake -E tar xf`）；补 `include/mpv/*.h` → `include/`（`media_kit_video` 按 `#include <client.h>` 找头）。
5. **WIL（`Microsoft.Windows.ImplementationLibrary`）离线预置**：从 `%USERPROFILE%\.nuget\packages\...\1.0.210803.1` 直接铺到 `build\packages\Microsoft.Windows.ImplementationLibrary`，并对 `audioplayers_windows` 打三个幂等补丁：`.targets` → include 目录、WIL 已就位时跳过 `FetchContent_MakeAvailable(nuget)`、跳过 `nuget install` 并 `set(ret 0)`。**实测清空 build 后 `api.nuget.org` 不可达也不会再卡住配置**。
6. **规范化 `windows/flutter/ephemeral/generated_config.cmake`**：强制 `FLUTTER_TARGET=<repo>/client/lib/main.dart`、`TRACK_WIDGET_CREATION=false`、`TREE_SHAKE_ICONS=false`，并按需注入 `DART_DEFINES=ZFVOICE_API_BASE_URL=...`。此前该文件会被 `flutter test` 覆写成临时 `flutter_test_listener/listener.dart`，清空 build 后 assemble 会去读已删除的临时文件而失败。
7. CMake 配置 + `--target flutter_assemble`（先生成引擎与 AOT 产物，避免 Ninja 不等待 `flutter_windows.dll.lib`）。
8. `--target install` 编译，清空并同步到 `dist\ZFVoice-Windows-Cloud`（剔除 `CMakeFiles`、`cmake_install.cmake`）。

参数：`-FlutterRoot`、`-ApiBaseUrl`、`-Jobs`、`-Proxy`、`-DistDir`、`-SkipDistSync`。

### 2. 服务端小改

| 文件 | 改动 |
| --- | --- |
| `server/internal/hostruntime/runtime_windows.go` | 新增 `ZFVOICE_LIVEKIT_EXTERNAL=1` 开关与 `liveKitExternal()`：媒体节点由外部已部署节点承担时，本进程只注册控制面 / 心跳 / 数据面，不再托管本地 LiveKit 子进程 |

### 3. 文档与工具入库

- `docs/LOCAL_CLIENT_SPEC.md`（41 KB，需求规格 v1 + 2.3/2.8 契约 + M0–M6 任务拆解 + 附录 A 基线 / B 冲突清单）。
- `client/tool/livekit_media_check.dart`：新增 `TrackPublishedEvent` / `TrackSubscriptionExceptionEvent` / `RoomConnectedEvent` / `LocalTrackPublishedEvent` 观测、观众 token payload 解码、`ZF_READY_FILE` 排查窗口（诊断用，不参与正式链路）。

---

## 二、验证证据

环境：Windows 10/11 + VS 2022 BuildTools（MSVC 14.44.35207，已含 ATL）+ CMake 3.x + Ninja；Flutter 3.24.5 / Dart 3.5.4（`D:\Tools\flutter`）。

### 2.1 构建（清空 build 后一条命令）

```powershell
Remove-Item -LiteralPath 'D:\ZF-voice\client\build' -Recurse -Force
pwsh -File 'D:\ZF-voice\tools\windows-build.ps1' `
  -ApiBaseUrl 'https://zfvoice-control-plane.zfsn114514.workers.dev' `
  -Proxy 'http://127.0.0.1:7890'
```

结果：8 步全部通过，`Build files have been written to: D:/ZF-voice/client/build/windows_ninja`，
`编译完成：D:\ZF-voice\client\build\windows_ninja\runner\zfvoice_client.exe`，
`产物已同步：D:\ZF-voice\dist\ZFVoice-Windows-Cloud（38 个文件，94.0 MB）`。
其中 WIL 走离线铺开（日志：`已从 NuGet 全局缓存铺开 WIL 1.0.210803.1（免联网）`），
mpv / ANGLE 均命中 MD5 校验。

### 2.2 静态检查与测试

| 命令 | 结果 |
| --- | --- |
| `flutter analyze`（`client/`） | `No issues found! (ran in 14.4s)` |
| `flutter test`（`client/`） | `01:07 +440: All tests passed!` |
| `node --test`（`control-plane/worker/`） | `# tests 217 / # pass 217 / # fail 0` |

### 2.3 产物烟测

`dist\ZFVoice-Windows-Cloud\zfvoice_client.exe` 启动后：

| 时间 | 存活 | 窗口标题 | 常驻内存 |
| --- | --- | --- | --- |
| 3 s | 是 | `ZFVoice` | 111.3 MB |
| 8 s | 是 | `ZFVoice` | 111.2 MB |
| 14 s | 是 | `ZFVoice` | 111.2 MB |

无崩溃、无退出，随后手动结束进程。

### 2.4 产物组成（前 6 大文件）

`libmpv-2.dll` 28.40 MB、`libwebrtc.dll` 17.60 MB、`flutter_windows.dll` 17.30 MB、
`app.so` 8.50 MB、`libGLESv2.dll` 7.10 MB、`d3dcompiler_47.dll` 4.70 MB。

---

## 三、直播观众端订阅：结论（未打通）

**判定：失败环在发布端媒体平面，不在观众侧。** 30 分钟时限内已排除观众侧全部嫌疑，并取到决定性服务端证据。

### 已排除项（带证据）

1. **观众 token grant 正确**：token payload 解码为
   `{"iss":"17550ae503cd070178cd6838","sub":"media-verify-viewer",...,"video":{"roomJoin":true,"room":"live-media-verify","canPublish":false,"canSubscribe":true,"canPublishData":true}}`；
   服务端 admin 复核观众 `can_subscribe:true / can_publish:false`，`iss` 与节点 `livekit.yaml` 的 key 完全匹配。
2. **autoSubscribe 与监听时序正确**：`livekit_client 2.3.3` 的 `ConnectOptions.autoSubscribe` 默认 `true`（`options.dart:67`），观众侧还显式传 `autoSubscribe: true`；`TrackSubscribedEvent` / `TrackPublishedEvent` / `ParticipantConnectedEvent` 均在 `connect()` **之前**绑定。实测仅收到 `RoomConnectedEvent`，无 `TrackPublished`、无订阅异常。
3. **两端确实进房**：观众侧 `remoteParticipants=1`，能看见主播 presence。

### 决定性证据

`RoomService/ListParticipants` 在房间活跃窗口内查询：

- 主播 `media-verify-pub`：`state=ACTIVE`、`tracks:[]`、`data_tracks:[]`、`is_publisher:false`、`client_protocol:0`、`can_publish:true`。
- 观众 `media-verify-viewer`：`can_publish:false`、`can_subscribe:true`。

即：本地日志的 `LocalTrackPublished: microphone` 只代表 `engine.addTrack` 信号被服务端 ack 后本地建轨成功
（`livekit_client` 的 `local.dart:81` ack → `local.dart:126` 触发本地事件；`local.dart:101` 的 `publisher.pc.addTransceiver` 若 PC 为 null 会被 `?.` 静默略过），
**不代表 SDP/ICE 协商落地**；服务端 participant 上没有任何轨道，观众自然订阅不到。

### 版本

节点实测 `livekit-server.exe --version` = **1.13.11**（此前记录的 1.14.1 不准确）；
客户端 `livekit_client 2.3.3` + `flutter_webrtc 0.12.5+hotfix.2`。
SDK 未声明对服务端的硬性最低版本，也无服务端报错支撑版本冲突，**暂不判定为根因**，列为待排除。

### 下一步（一次实验分离两个子因）

1. 改造 `client/tool/livekit_media_check.dart`：主播改用 `LocalVideoTrack.createScreenShareTrack`（合成/屏幕共享轨，绕开采集设备），同时打印 publisher PC 的 `connectionState`、join 响应 `serverVersion`、`onTrackPublished` 信令回执。
2. 房间活跃窗口内再跑一次 `ListParticipants`：
   - 合成轨仍 `tracks=[]` → 锁定 **publisher SDP/ICE 协商环**（查 `rtc.use_external_ip`、UDP 50000-50001 回环候选、STUN 配置）；
   - 合成轨 `tracks=[1]` → 锁定 **麦克风采集环**（本机端点全是 Pico / Virtual Desktop / THS-319 等虚拟设备，可能不产帧）。
3. 若确认是 ICE：本机回环验证建议临时置 `rtc.use_external_ip: false` 并固定 UDP 端口段可直连；若要保外网可用，再单独验证 `use_external_ip` 下的候选可达性。

---

## 四、遗留项

| 编号 | 内容 | 现状 |
| --- | --- | --- |
| L-1 | Windows 包体 94 MB | `libmpv-2.dll`（28.4 MB）+ `libwebrtc.dll`（17.6 MB）+ `flutter_windows.dll`（17.3 MB）占 67%；后续可考虑 mpv 精简构建 / 延迟加载视频背景依赖 |
| L-2 | 镜像 D1 `sync_events.payload_json` 为空 `{}`、`applied_at=null` | 事件已能落库（`event_id` 正常生成），站点侧消费端尚未回填 payload / 标记应用；客户端对账目前靠 `snapshot` 拉取，功能不受阻 |
| L-3 | 直播观众端订阅 | 未打通，根因见第三节 |
| L-4 | **B-4**：旧 5 GB 分块附件通道是否保留给「文件」功能 | 待用户拍板；当前客户端按「聊天附件 8 MiB、走新链路」实现 |
| L-5 | **B-6**：旧多租户 `servers` 页面/路由是否移除 | 待用户拍板；客户端未接旧 `servers` 链路 |
| L-6 | 历史账号镜像未推送（`pushed_to_site=0`） | `admin` / `zfsn` / `aaa` / `jumpsh` / `111` 因站点侧身份冲突被拒绝 apply，属预期；新注册账号已 `pushed_to_site=1` |
| L-7 | LiveKit 服务端 1.13.11 与客户端 2.3.3 组合 | 未证伪，随 L-3 的分离实验一起验证 |

---

## 五、快速使用

```powershell
# 从零构建（自动处理 ATL / mpv / ANGLE / WIL / 依赖符号链接）
.\tools\windows-build.ps1 -ApiBaseUrl https://zfvoice-control-plane.zfsn114514.workers.dev

# 只编译不同步 dist
.\tools\windows-build.ps1 -SkipDistSync

# 产物
dist\ZFVoice-Windows-Cloud\zfvoice_client.exe
```

镜像控制面部署（`control-plane/worker/`，生产配置 `wrangler.prod.toml` 按约定不入库）：

```powershell
npx wrangler deploy -c wrangler.prod.toml
```

密钥统一存放 `dist\patches\secret-note.txt`（`dist/` 已被 `.gitignore` 覆盖，禁止提交）。