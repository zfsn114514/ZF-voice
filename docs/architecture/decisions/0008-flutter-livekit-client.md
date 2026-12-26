# ADR-0008：Flutter 客户端实时语音集成与 LiveKit SDK 版本锁定

- 状态：已接受（客户端连接层已实现并通过本地测试；真实主机/真机联调未完成）
- 关联任务：D-01（LiveKit 客户端连接）、D-02（音频设备与处理，部分）、D-03（房间状态与实时事件，部分）
- 前置决策：[ADR-0002](0002-host-livekit-status-api.md)（LiveKit 状态）、[ADR-0003](0003-api-contract.md)（跨平台契约）、[ADR-0006](0006-host-file-transfer.md)（数据面 Token 语义）
- 权威文档：[ARCHITECTURE.md](../../ARCHITECTURE.md)、[AGENT_TASKS.md](../../AGENT_TASKS.md)、`docs/contracts/paths/livekit.yaml`

## 背景

客户端必须具备真实语音能力，不能用占位控件伪装。技术选型已确定统一使用 LiveKit SFU，因此 Flutter 端必须引入官方 `livekit_client`（其原生 WebRTC 由 `flutter_webrtc` 提供）。约束在于工具链被 CI 固定为 Flutter 3.24.5 / Dart 3.5.4：

- `livekit_client` 2.4.0 起要求 `Dart >= 3.6.0`；2.6.0 起要求 `Flutter >= 3.27`；2.12.0 起要求 `Dart >= 3.10` / `Flutter >= 3.38`。
- 2.4.0 起依赖 `collection ^1.19.1`，与 Flutter 3.24 固定的 `collection 1.18.0` 冲突，无法解析。

同时需要保证：Token 只由控制平面签发；ICE 仅 STUN、不使用 TURN；连接失败必须可区分鉴权、TLS、信令与媒体问题；测试不得依赖原生 WebRTC。

## 决策

1. **锁定 `livekit_client 2.3.3`**：这是仍兼容 Dart 3.5.4 / Flutter 3.24.5 且满足 `collection >= 1.16.0` 的最后一个稳定版本线。升级 SDK 必须以升级 Flutter/Dart 工具链或调整 CI 固定版本为前提，单独升级依赖不可行。
2. **锁定 `flutter_webrtc 0.12.5+hotfix.2`**：`livekit_client` 只约束 `^0.12.5`，pub 会解析到 0.12.12，而 0.12.6 起使用 Flutter 3.27+ 的 `TextureRegistry.SurfaceProducer`，在 Flutter 3.24.5 上 `javac` 直接报“找不到符号”。固定该版本作为直接依赖仅用于约束传递版本，业务代码不调用 WebRTC API。
3. **网关抽象隔离 SDK**：`VoiceRoomGateway` 只暴露 `connect / disconnect / setMicrophoneEnabled / listAudioDevices / selectAudioDevice / applyAudioProcessing / setParticipantVolume / supportsOutputSelection / dispose` 与九类事件（含设备变更与数据通道）；`LiveKitVoiceGateway` 负责 SDK 事件归约、设备枚举/切换、成员音量与错误映射。控制器、UI 与测试只依赖抽象，`flutter test` 不加载原生插件。
4. **凭据顺序服务端权威**：加入先调 `POST /v1/channels/{id}/join`（密码/白名单/封禁/容量），再调 `POST /v1/channels/{id}/livekit-token`；`canPublish`/`canSubscribe` 与 `roomName` 以 Token 响应为准，客户端不自报角色或能力，不在日志中输出 Token。
5. **ICE 由服主 SFU 下发**：客户端不覆盖 `RTCConfiguration`，LiveKit 会在 JoinResponse 中返回服务端配置的 STUN 列表；v1 不使用 TURN，语音代码不直接调用 WebRTC 采集/渲染 API（`flutter_webrtc` 仅作为版本约束与成员音量适配的依赖）。
6. **失败分类与脱敏**：`authorization / token / discovery / tls / signaling / media / timeout / internal` 八类；展示文案统一 `redactSensitive` 并截断 160 字符。401/`expired` 触发本地会话清除。
7. **房间状态归约规则**：重复加入事件按 identity 去重；未见过 identity 的更新直接忽略（防止幽灵成员）；重连成功后以服务端快照覆盖本地列表；主动离开不判定为失败；麦克风默认关闭。
8. **平台能力诚实呈现**：面板明确显示“仅 STUN + TCP 回退（不使用 TURN），部分受限网络可能无法连通”；不承诺全网络可用。
9. **音频设备与处理按 SDK 真实能力实现**：设备枚举用 `Hardware.audioInputs()/audioOutputs()`，输入切换用 `Hardware.selectAudioInput` + `LocalAudioTrack.setDeviceId`；扬声器切换仅桌面端启用（`lkPlatformIsDesktop()`），移动端提示不支持。降噪/回声消除/自动增益/高通滤波通过 `AudioCaptureOptions` 下发，已发布轨道必须 `restartTrack` 才会生效（SDK 对已存在 publication 的 `setMicrophoneEnabled(true)` 只 unmute），因此网关维护 `_captureOptionsDirty`：麦克风关闭时记录设置，下次开启后重启轨道。设备热插拔监听 `Hardware.onDeviceChange`，控制器据此重新枚举并清理失效选择。由于 2.3.3 无 `LocalAudioTrack.setVolume`，输入采集增益仍未提供，不做假控件。
10. **PTT 与本地设置由客户端负责**：PTT 在频道页注册 `HardwareKeyboard` 全局处理器，默认 F8、可重新捕获，按住开启麦克风、松开静音；输入框聚焦或弹窗打开时不消费按键，但松开事件始终用于结束 PTT，避免麦克风常开。设备、处理开关、PTT 绑定、成员音量与提示音开关通过 `path_provider` 写入应用支持目录 `voice_settings.json`，进房后自动恢复；设置不进入控制平面契约，也不跨设备同步。文件读写失败按“无设置”降级，不能阻塞语音连接。
11. **成员音量直接作用于订阅轨道**：远端成员音量（0–200%）由网关调用 `flutter_webrtc` 的 `Helper.setVolume` 调整 `RemoteAudioTrack.mediaStreamTrack`，不改变其他成员听到的混音；网关按 identity 记住音量，并在 `TrackSubscribed` 时重新应用。提示音使用 `audioplayers` 播放 `assets/audio/` 下的短 WAV，只在本机播放；`VoicePresenceSoundTracker` 对首次连接快照和重连恢复只建立基线，避免把已有成员误报为“加入”。播放失败静默降级。
12. **聊天实时刷新只使用数据通道做信号**：聊天正文仍以 REST/数据库为唯一事实源；语音房间内发送成功后通过 LiveKit 可靠数据通道广播 `chat.updated`（topic `zfvoice.chat`，仅含频道与消息 ID），接收端校验版本/类型/频道后去抖拉取最新一页并按 messageId 去重合并。数据通道负载不被信任为正文，伪造广播最多触发一次可忽略的 REST 刷新；语音连接从重连恢复为已连接时额外触发一次补拉，弥补断线期间错过的信号。

## 后果与边界

- 2.3.3 早于当前 LiveKit 服务端多个版本，可能缺少新协议特性；在工具链升级前接受该限制，真实联调时必须验证与 LiveKit v1.14.1 的兼容性。
- Android 构建必须使用 **JDK 17**：AGP 8.1.0 在 JDK 21 下对 `android-34/core-for-system-modules.jar` 执行 `jlink` 会报 `ModuleTarget is malformed`，JDK 25 与 Gradle 8.3 也不兼容。
- 本机 Gradle(JVM) 访问 Maven Central 出现 TLS 握手中断时，仅通过临时本地镜像完成构建验证，仓库内构建配置不变；该镜像脚本已在验证后删除。
- Windows 构建仍受 Visual Studio C++ 工具链缺失阻塞，不能据此宣称 Windows 语音可用。
- 设备枚举/切换、降噪/回声消除/AGC/高通滤波、PTT、成员音量、加入/离开提示音、桌面屏幕共享（480p–4K 档位）与本地设置持久化已落地；输入音量、VAD、音频焦点与蓝牙行为仍属 D-02 未完成部分；屏幕共享内容类型、系统音频与移动端/真机权限验收未完成；Token 到期后的换票重连策略未实现。

## 验证

- `flutter analyze`：No issues found（Flutter 3.24.5 / Dart 3.5.4）。
- `flutter test`：261 项全部通过，其中语音失败分类 7 项、设置持久化 5 项、提示音归约 5 项、控制器 32 项（含设备、处理、PTT、成员音量、数据通道信号、重连补拉、屏幕共享与设置恢复）、面板 7 项（含音频设置、PTT、成员音量、提示音与屏幕共享）；资料页改密 4 项、资料控制器 3 项、聊天刷新 6 项、外观控制器 5 项、OAuth 回调 3 项。
- `flutter build apk --debug`：JDK 17 + AGP 8.1.0 + Gradle 8.3 构建成功，产物约 126 MB（含 WebRTC 与 audioplayers 原生库）；未在真机安装运行。
- 真实 LiveKit 主机、真实 Token、断网重连与 NAT/CGNAT 环境尚未验证。