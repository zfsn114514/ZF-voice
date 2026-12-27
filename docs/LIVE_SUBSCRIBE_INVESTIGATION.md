# 直播观众端订阅排查报告（LIVE_SUBSCRIBE_INVESTIGATION）

- 日期：2026-12-27
- 仓库：`D:\ZF-voice`（分支 `main`，HEAD `e4a062b`）
- 范围：客户端直播「主播发布 → 服务端落轨 → 观众订阅 → 观众上屏」整条媒体平面链路
- 边界：站点 `D:\ZFSNwebsite` 下所有文件只读，本次未做任何修改；密钥与临时节点配置均在 `tmp/`、`dist/`（已 gitignore），未进入仓库。

## 1. 结论先行

1. **客户端订阅逻辑、令牌 grant、autoSubscribe、事件监听时序均正常**。对照实验在自建本地节点（`use_external_ip: false`）上端到端打通：主播发布屏幕共享视频，观众进程收到 `TrackSubscribedEvent`，`inbound-rtp` 实测 `framesDecoded=7`、`bytesReceived>0`，首帧回调为真。
2. **上一轮「主播媒体根本没落地」的判断被本轮证据推翻**。在站点节点（`use_external_ip: true`）复测：主播 leg 正常落地——Twirp `ListParticipants` 显示主播 `tracks=2`（audio+video）、`is_publisher=true`、`state=ACTIVE`，`outbound-rtp` 实测 `bytesSent=554480`、`framesEncoded=63`。
3. **站点节点失败点在观众 leg 的 ICE/媒体面**：观众信令进房、`TrackPublished`/`TrackSubscribed` 事件全部到达，但 subscriber `PeerConnection` 停在 `Checking`，最终抛
   `MediaConnectException: Timed out waiting for PeerConnection to connect, please check your network for ice connectivity`，`framesDecoded=0`、`bytesReceived=0`。
4. **根因方向锁定为媒体面网络/ICE 配置**，不是客户端代码 bug：`rtc.use_external_ip: true` 在 ICE 候选里广播公网/WAN 地址；本机作为主播和观众同时在同一内网（`192.168.0.100`），hairpin 回公网候选受限；站点 UDP 媒体端口池极小（`50000–50001`，end 为开区间上界，实际仅 `50000` 可用），且路由器/防火墙未见对该 UDP 段的转发；当前架构**不部署 TURN**，UDP 不通时无第三条回退路径。
5. 客户端已落地正式改造：无摄像头时自动降级屏幕共享并在 UI 明示提示；摄像头/屏幕切换开关既有保留。单测覆盖降级三条路径，`flutter analyze` 0 告警、`flutter test` 443 全绿。

> 诚实声明：**音频轨本轮未完成端到端出帧验证**。本机麦克风为虚拟端点，本地音频轨已建立（`enabled=true`、`muted=false`、`getSettings()` 含 deviceId），但两轮本地节点与站点节点采样到的 `outbound-rtp` 音频 `bytesSent=null/0`、观众侧 `inboundAudioBytes=0`。不能宣称音频 E2E 通过。设备层证据见 §4.3。

## 2. 实验矩阵

### 2.1 两个节点配置对照

| 项 | 站点节点（只读，不得改） | 自建对照节点（tmp，不提交） |
|---|---|---|
| 进程 | PID 8956，`D:\ZFSNwebsite\tools\livekit\livekit-server.exe` | PID 26372，`D:\ZF-voice\tmp\livekit-local\livekit-server.exe` |
| API/WebSocket | TCP 7880 | TCP 7980 |
| ICE/TCP fallback | TCP 7881 | TCP 7981 |
| UDP 媒体端口池 | `50000`–`50001`（end 开区间 → 实际仅 50000） | `51000`–`51101` |
| `rtc.use_external_ip` | `true` | `false` |
| `room.auto_create` | `true` | `true` |
| keys | 同一对（取自 `dist/patches/secret-note.txt`，不落仓库） | 同一对 |

### 2.2 链路结果对照

| 阶段 | 7980（use_external_ip=false） | 7880（use_external_ip=true） |
|---|---|---|
| 主播信令进房 | ✅ | ✅ |
| 主播本地视频轨发布 | ✅ 屏幕共享 | ✅ 屏幕共享 |
| 主播 outbound RTP | ✅ 两轮 `bytesSent=198499/732891`，`framesEncoded=45/35` | ✅ `bytesSent=554480`，`framesEncoded=63` |
| 服务端见主播轨（Twirp） | ✅ `tracks=2`、`is_publisher=true`、`ACTIVE` | ✅ `tracks=2`、`is_publisher=true`、`ACTIVE` |
| 观众信令进房 | ✅ | ✅ |
| 观众 `TrackPublished` 事件 | ✅ audio + video | ✅ audio + video |
| 观众 `TrackSubscribedEvent` | ✅ audio + video | ✅ audio + video |
| 观众 subscriber PC | ✅ `Connected`/`Completed` | ❌ `Checking` → 超时异常，随后 `pc=null` |
| 观众 inbound RTP | ✅ `bytesReceived=206505/169496`，`framesDecoded=7/7` | ❌ `bytesReceived=0`，`framesDecoded=0` |
| 首帧上屏 | ✅ `firstFrame=true` | ❌ `firstFrame=false` |
| 音频 E2E | ⚠️ 未验证（出站音频 0 字节） | ⚠️ 未验证（出站音频 0 字节） |

## 3. 复现方式与工具

诊断入口：`client/tool/livekit_media_check.dart`（独立 AOT 可执行入口，真实原生运行时；不依赖 `flutter test -d windows`——后者在 link.exe 阶段超时）。

运行流（详见该文件头注释）：

1. 把 `client/windows/flutter/ephemeral/generated_config.cmake` 的 `FLUTTER_TARGET` 指到本工具入口；
2. `cmake --build client\build\windows_ninja --target flutter_assemble`；
3. 把产物 `app.so` 复制到 `client\build\windows_ninja\runner\data\app.so`；
4. 启动 `runner\zfvoice_client.exe`，环境变量：
   `ZF_LIVEKIT_URL` / `ZF_LIVEKIT_KEY` / `ZF_LIVEKIT_SECRET` / `ZF_ROOM` / `ZF_PUB_ID` / `ZF_VIEW_ID` / `ZF_VIDEO_SOURCE=screen|camera` / `ZF_WAIT_SECONDS` / `ZF_VERIFY_DIR` / `ZF_CHECK_OUT` / `ZF_READY_FILE`。

证据产物目录：`D:\ZF-voice\tmp\live-verify\`（已 gitignore，不提交）：

- `evidence-7980.json`、`media-evidence.json`：7980 两轮结构化结果
- `evidence-7880.json`：7880 一轮结构化结果
- `stdout-7980.txt`、`stdout-7980b.txt`、`stdout-7880.txt`：原始日志（`[LIVEKIT-MEDIA]` 前缀）
- `result-7980.txt`、`result-7980b.txt`、`result-7880.txt`：结果落盘文件

## 4. 原始证据

### 4.1 7980 本地节点（use_external_ip=false）——链路通过

第一轮（`stdout-7980.txt` / `evidence-7980.json`，房间 `live-verify-7980`）：

- 主播 PC 状态：`Connected / Completed`（line 19）。
- 主播 outbound video 最终统计（line 25）：
  `bytesSent=198499, packetsSent=1594, framesEncoded=45, frameWidth=960, frameHeight=540`。
- Twirp `ListParticipants` HTTP 200，主播记录（line 29–31）：
  `tracks=2`（`TR_AMHWXnr3r4Th7w` AUDIO/microphone、`TR_VSc3vtEhyfEUYc` VIDEO/screenshare 1280×720），`is_publisher=true`，`state=ACTIVE`，`client_protocol=0`。
- 观众 `TrackPublished` audio/video（line 32–33），subscriber PC `Connected`（line 38）。
- 观众 inbound video 最终统计（line 41）：
  `bytesReceived=206505, packetsReceived=180, framesReceived=7, framesDecoded=7, frameWidth=1920, frameHeight=1080`。
- 上屏判定（line 42、45）：`首帧=true framesDecoded=7 bytesReceived=206505`，`订阅并上屏视频: 成功`。

第二轮（`stdout-7980b.txt` / `media-evidence.json`，房间 `live-verify-7980b`）：

- 主播 outbound video（line 27）：`bytesSent=732891, packetsSent=837, framesEncoded=35, 1920×1080`。
- 服务端主播 `tracks=2`、`is_publisher=true`、`ACTIVE`。
- 观众 inbound video（line 49）：`bytesReceived=169496, packetsReceived=150, framesReceived=7, framesDecoded=7, 1920×1080`；`首帧=true`（line 50、53）。

### 4.2 7880 站点节点（use_external_ip=true）——观众媒体面失败

房间 `live-verify-7880`（`stdout-7880.txt` / `evidence-7880.json`）：

**主播 leg（正常落地）**

- 主播本地候选（line 19，8 条 host）：UDP `192.168.0.100:65148`、IPv6 `2408:8221:1213:3490::1000` 等。
- 主播远端候选（line 20，16 条）：UDP `115.48.146.200:50001`、`2408:8221:1213:3490::1000:50001`、IPv6 `…50000`，以及 TCP `7881` passive。
- 主播 PC `Connected`（line 21）；outbound video 采样（line 22–26）：
  `t=12s bytesSent=500371 framesEncoded=53`；最终（line 27）`bytesSent=554480, packetsSent=1507, framesEncoded=63, 1920×1080`。
- Twirp 服务端（line 29–31）：主播 `PA_fKsFeUCgadKq`，`tracks=2`（AUDIO `TR_AMBxRTZCjCBN4V`、VIDEO `TR_VSzXiwV9benoWH` 1280×720），`is_publisher=true`，`state=ACTIVE`，`client_protocol=0`。

**观众 leg（ICE 超时）**

- 观众 `RoomConnectedEvent`（line 33）；`TrackPublished` audio/video（line 34–35）；`TrackSubscribed` audio/video（line 36–37）。
- 观众连接异常（line 39）：
  `LiveKit Exception: [MediaConnectException] Timed out waiting for PeerConnection to connect, please check your network for ice connectivity`。
- 观众本地候选（line 41，5 条）：UDP host `192.168.0.100:53292`、IPv6 host，以及 srflx `115.48.146.200:53292`（`raddr 192.168.0.100`）。
- 观众远端候选（line 42，8 条）：**只剩 TCP `7881` passive，无任何 UDP 50000/50001 媒体候选**：
  `115.48.146.200:7881`、IPv6 `…:7881` ×3，TCP passive。
- subscriber PC 状态（line 43）：`New / Checking`，始终未进入 `Connected`。
- 观众最终快照（line 55、58）：`订阅轨=[audio, video] 首帧=false 画面=0x0 framesDecoded=0 bytesReceived=0 framesReceived=0 audioBytesReceived=0`；`订阅并上屏视频: 失败`。
- 结果（line 62）：`videoOk=false audioOk=false`。

**网络探测（2026-12-27 复测）**

- 本机 LAN：`192.168.0.100`（以太网）；公网/srflx：`115.48.146.200`。
- `Test-NetConnection 115.48.146.200:7881` → `TcpTestSucceeded=True`；
- `Test-NetConnection 115.48.146.200:7880` → `TcpTestSucceeded=False`；
- UDP 50000/50001 对外可达性**未做直连验证**（见 §7 剩余风险）。

### 4.3 音频设备层证据（未出帧，不假称通过）

- 7980b 本地音轨（`stdout-7980b.txt` line 9）：`name=microphone kind=audio enabled=true muted=false`，`getSettings()`：
  `channelCount:1, deviceId:{0.0.1.00000000}.{21cc3b4f-…}, echoCancellation:true, kind:audioinput, latency:0, noiseSuppression:true`。
- 三轮（7980、7980b、7880）日志：主播音频 `bytesSent=null`，观众 `audioBytesReceived=0`；结构化证据 `audioOk=false`，note 为「本地轨已建立但 outbound bytesSent=0（虚拟端点可能不产帧）」。
- 结论：音频采集轨可建，但虚拟端点在本轮窗口内未产生可编码帧（或全程静音被 DTX 抑制）。音频 E2E 不在本轮通过范围内，需在真实麦克风上复测。

## 5. 根因分析

### 5.1 排除项（已用证据排除）

- **观众令牌/权限**：观众订阅权限 `can_subscribe=true`；事件链路上 `TrackPublished` → `TrackSubscribed` 完整到达。
- **autoSubscribe / 监听时序**：7980 同一套客户端代码、同一套监听机制直接打通；时序与监听无缺陷。
- **客户端渲染装配**：7980 观众侧 `RTCVideoRenderer` 挂载、首帧回调、`framesDecoded>0` 均验证通过；7880 在到达渲染装配前，媒体 PC 已超时断开。
- **主播发布端 SDK/编码**：7880 主播 outbound 持续出帧（`framesEncoded=63`、`bytesSent=554480`），服务端落轨 `tracks=2`。

### 5.2 锁定项：媒体面 ICE / UDP 网络配置

1. **`use_external_ip: true`** 让节点在 ICE 候选里对外宣告 WAN/公网地址（`115.48.146.200`、IPv6 `2408:…`），而不是本机/内网地址。主播与观众同在 `192.168.0.100` 内网时，回程需要做 NAT hairpin；家用路由器 hairpin 通常不支持或被策略限制，公网候选不可达。
2. **UDP 媒体端口池过小**：站点配置 `port_range_start=50000`、`port_range_end=50001`，LiveKit 的 end 为开区间上界，实际只有 `50000` 一个 UDP 端口；并发与候选复用空间不足，且未见路由器对该 UDP 段做入站转发（既有 `LIVEKIT_HOSTING.md` 的规划是 UDP `50000–60000`，与站点实际配置不一致）。
3. **无 TURN 回退**：当前架构明确不部署 TURN。UDP 不通、TCP 7881 仅作为 ICE/TCP fallback 时，若 TCP 回退协商也未完成（本轮 subscriber 远端候选里 UDP 候选缺失，仅余 TCP 7881 passive），媒体面没有第三条路径可走。
4. 信令走 TCP 7880/7881，与媒体面解耦，所以「人能进房、事件能到、轨没有媒体流」与本轮观测完全吻合。

### 5.3 与上一轮结论的差异

上一轮依据：站点节点 `ListParticipants` 显示主播 `tracks:[], is_publisher:false, client_protocol:0`，判定发布端媒体平面未落地。本轮在同一站点节点复测，主播 `tracks=2`、`is_publisher=true`、outbound 持续出帧，**说明上一轮的「无轨」是当时当次的瞬时状态（可能为节点/会话尚未稳定或媒体面当时未连上），而非稳定的发布端缺陷**；稳定复现的失败点是观众侧 ICE。两轮的「client_protocol=0」为该 SDK/节点版本的正常回显，不代表故障。

## 6. 客户端正式修复（已留在仓库）

### 6.1 改动清单

| 文件 | 改动 |
|---|---|
| `client/lib/features/live/live_media_session.dart` | `LivePublishSession` 新增 `notice` getter；`publishVideo` 在摄像头发布抛错时降级为屏幕共享（`_source=screen`）并写入明示提示「未检测到可用摄像头，已自动切换为屏幕共享」，不静默；抽出 `publishCameraTrack()` / `publishScreenTrack(LiveQualitySpec)` / `_requireLocal()` 保护接缝，供测试桩覆盖。两路都失败时异常上抛，`videoPublished` 保持 false。 |
| `client/lib/features/live/broadcast_controller.dart` | `_connectPublishSession` 在发布完成后把会话实际生效的 `source` 与 `notice` 回写到控制器，供 UI 展示。 |
| `client/test/features/live/live_media_session_test.dart` | 新增 3 例：摄像头可用走摄像头不碰屏幕；摄像头失败降级屏幕且有明示提示；两路都失败抛错且 `videoPublished=false`。 |
| `client/tool/livekit_media_check.dart` | 诊断工具增强：桌面源枚举、ICE 候选/PC 状态/stats 采集、Twirp 反查、失败转储 subscriber 快照（工具文件，已跟踪，密钥全部来自环境变量，无硬编码）。 |

### 6.2 UI 现状

- 开播卡片 `_BroadcasterCard` 已有「摄像头 / 屏幕共享」`ChoiceChip` 切换（`live_view.dart` line 234–251），保留。
- 降级提示经 `broadcast.notice` 在直播状态条 `_LiveStatus` 渲染（`live_view.dart` line 299–304），不再只靠 toast。
- 桌面端默认推流源：无摄像头/摄像头权限拒绝时自动落到屏幕共享，状态条明示；用户仍可在开关上手动改回摄像头。

### 6.3 质量门禁

- `flutter analyze`：`No issues found!`（0 告警）。
- `flutter test`：`+443 All tests passed!`（基线 440 + 新增 3）。
- Windows Release 包已通过 `tools/windows-build.ps1`（Ninja 路线）重建，产物同步到 `dist/ZFVoice-Windows-Cloud`（39 个文件，94.0 MB）；构建后核对 `generated_config.cmake` 的 `FLUTTER_TARGET` 已还原为 `lib/main.dart`，`app.so` 为 main 产物。

## 7. 剩余风险与未验证项

1. **音频 E2E 未验证**：本机为虚拟音频端点，本轮未采到出站音频 RTP。需在真实麦克风设备上复测音频出站 `bytesSent>0`、观众侧 `inboundAudioBytes>0`。
2. **UDP 媒体端口对外可达性未直连探测**：本轮只测了 TCP 7880/7881。需要在路由器侧确认 UDP 50000（及规划段 50000–60000）的入站转发，或在节点侧抓包确认 UDP 候选是否真正发出。
3. **截图帧未落盘**：该 SDK 版本的 `RTCVideoRenderer` 纹理快照未暴露，上屏证据以观众 `inbound-rtp` 的 `framesDecoded=7` + `frameWidth/Height` + 首帧回调为准；`viewerResolution` 字段报 `0x0` 为渲染器尺寸回传口径问题，不影响 stats 判定。
4. **跨网络观众未测**：本轮主播/观众都在同一台内网机器。真实外部观众经公网接入时，UDP/TURN 链路行为还需在外部网络复测。
5. **站点配置不可由本任务修改**：以下运维动作只能由站点负责人在 `D:\ZFSNwebsite` 侧执行，本次未触碰。

## 8. 运维建议（站点侧，待执行；不在仓库内改站点文件）

> 以下为对站点 LiveKit 节点配置的建议，记录在客户端文档中；实际修改需站点负责人操作，客户端仓库不回写站点文件。

### 8.1 内网 / 本机验证场景

- 节点配置 `rtc.use_external_ip: false`，使 ICE 宣告内网/回环候选；同机或同内网主播观众即可打通（本轮 7980 已验证）。

### 8.2 公网部署场景

1. **扩大 UDP 媒体端口池**：把 `rtc.port_range_start/end` 调到规划段（如 `50000–60000`），并在路由器/主机防火墙做对应 UDP 入站转发；不要让 end 为开区间上界只留一个端口。
2. **确认 UDP 转发先于 TCP fallback**：UDP 是首选媒体传输；TCP 7881 不能放在 HTTP 负载均衡或 TLS 终止代理后面。
3. **评估 TURN**：当前不部署 TURN，因此在受限 NAT、企业网、CGNAT 或 UDP 被运营商拦截的网络下，无法保证外部观众接入；若需要覆盖这类网络，需补 TURN 服务与凭证下发。
4. **保持 `7880` 不直接暴露公网**：API/WebSocket 端口应由 TLS 反向代理对外提供 WSS，明文 7880 不对公网开放（与 `LIVEKIT_HOSTING.md` 一致）。
5. **排查 hairpin**：若主播与观众在同一内网但走公网地址宣告，家用路由器需开启 NAT 回环（hairpin NAT），否则内网互访会失败。

### 8.3 下次验证的一次实验（若继续跟进站点节点）

1. 在路由器侧确认/转发 UDP 50000（临时把站点端口池放宽到 50000–50060）；
2. 用 `livekit_media_check.dart` 对 7880 复测，重点看 subscriber 远端候选是否出现 UDP 媒体地址、`iceConnectionState` 是否进入 `Connected`；
3. 若 UDP 转发后仍只有 TCP 7881，再检查节点 TCP fallback 是否被代理终止、并评估补 TURN；
4. 换真实麦克风补音频 E2E 验证。

## 9. 待提交文件清单（供统一提交；本任务不执行 git commit/push）

```
M client/lib/features/live/broadcast_controller.dart
M client/lib/features/live/live_media_session.dart
M client/tool/livekit_media_check.dart
?? client/test/features/live/live_media_session_test.dart
?? docs/LIVE_SUBSCRIBE_INVESTIGATION.md   # 本报告
```

不提交（已 gitignore）：`tmp/`（对照节点 exe/yaml、证据日志与 JSON、app.so 备份）、`dist/`（构建产物、密钥笔记）。
