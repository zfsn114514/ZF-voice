/// 语音房间领域模型：与 LiveKit SDK 解耦，供控制器、界面与测试共用。
///
/// 这里不包含任何 Token、URL 之外的连接细节；Token 只存在于
/// [VoiceGatewayConnectRequest] 中，类型默认的 `toString` 不会打印字段，
/// 任何日志都必须先经过 `redactSensitive`。
library;

import 'dart:typed_data';

import 'package:zfvoice_client/features/control_plane/models.dart'
    show IceServer;

/// 语音连接阶段。
enum VoiceConnectionPhase {
  /// 尚未加入。
  idle,

  /// 正在向控制平面申请加入许可与短期 Token。
  requestingToken,

  /// 已拿到 Token，正在建立信令与媒体连接。
  connecting,

  /// 已连接，可收发音频。
  connected,

  /// 网络中断后 SDK 自动重连中。
  reconnecting,

  /// 加入或连接失败，可重试。
  failed;

  /// 是否处于“正在加入”的中间态。
  bool get isBusy =>
      this == VoiceConnectionPhase.requestingToken ||
      this == VoiceConnectionPhase.connecting;

  /// 是否仍在房间内（含重连）。
  bool get isInRoom =>
      this == VoiceConnectionPhase.connected ||
      this == VoiceConnectionPhase.reconnecting;
}

/// 参与者网络质量（映射 LiveKit `ConnectionQuality`）。
enum VoiceConnectionQuality { unknown, excellent, good, poor, lost }

extension VoiceConnectionQualityLabel on VoiceConnectionQuality {
  String get label => switch (this) {
        VoiceConnectionQuality.excellent => '网络极佳',
        VoiceConnectionQuality.good => '网络良好',
        VoiceConnectionQuality.poor => '网络较差',
        VoiceConnectionQuality.lost => '网络中断',
        VoiceConnectionQuality.unknown => '网络状态未知',
      };
}

/// 连接失败分类：把发现、鉴权、凭据、TLS、信令、媒体与超时区分开，
/// 避免统一显示“连接失败”导致用户无法判断是密码、网络还是 NAT 问题。
enum VoiceFailureKind {
  /// 服务器地址不可达或地址格式错误。
  discovery,

  /// 登录失效、被封禁、密码错误等权限问题。
  authorization,

  /// 控制平面签发加入许可或 LiveKit Token 失败。
  token,

  /// TLS 证书或加密握手失败。
  tls,

  /// 信令连接失败（WebSocket/房间不存在）。
  signaling,

  /// 媒体连通失败（ICE/NAT/防火墙，v1 无 TURN）。
  media,

  /// 连接超时。
  timeout,

  /// 其他内部错误。
  internal,
}

extension VoiceFailureKindText on VoiceFailureKind {
  /// 简短分类名称。
  String get label => switch (this) {
        VoiceFailureKind.discovery => '无法访问语音服务器',
        VoiceFailureKind.authorization => '没有加入权限',
        VoiceFailureKind.token => '获取语音凭据失败',
        VoiceFailureKind.tls => '安全连接失败',
        VoiceFailureKind.signaling => '信令连接失败',
        VoiceFailureKind.media => '媒体连接失败',
        VoiceFailureKind.timeout => '连接超时',
        VoiceFailureKind.internal => '语音连接出错',
      };

  /// 可执行的下一步建议（不承诺全网络可用）。
  String get hint => switch (this) {
        VoiceFailureKind.discovery => '请确认服务器地址正确且主机在线，稍后重试。',
        VoiceFailureKind.authorization => '请重新登录，或向服主确认频道密码、白名单与封禁状态。',
        VoiceFailureKind.token => '控制平面暂时无法签发语音凭据，请稍后重试。',
        VoiceFailureKind.tls => '服务器证书校验未通过，请确认主机使用有效证书。',
        VoiceFailureKind.signaling => '信令端口不可达，请确认主机端口开放且房间存在。',
        VoiceFailureKind.media => '媒体端口不可达。当前版本不使用 TURN，受限 NAT 或防火墙下可能无法连通。',
        VoiceFailureKind.timeout => '网络响应超时，请检查网络后重试。',
        VoiceFailureKind.internal => '请重试；若持续失败请查看主机日志。',
      };
}

/// 房间内的参与者快照。
class VoiceParticipant {
  const VoiceParticipant({
    required this.identity,
    required this.name,
    required this.isLocal,
    required this.isMuted,
    required this.isSpeaking,
    this.quality = VoiceConnectionQuality.unknown,
    this.audioLevel = 0,
  });

  /// LiveKit 参与者唯一标识（与账户 ID 相关，仅用于房间内匹配）。
  final String identity;

  /// 展示名；为空时回退到 [identity]。
  final String name;

  final bool isLocal;
  final bool isMuted;
  final bool isSpeaking;
  final VoiceConnectionQuality quality;

  /// 实时电平（0..1，SDK 上报；不可用时为 0）。
  final double audioLevel;

  VoiceParticipant copyWith({
    String? name,
    bool? isMuted,
    bool? isSpeaking,
    VoiceConnectionQuality? quality,
    double? audioLevel,
  }) {
    return VoiceParticipant(
      identity: identity,
      name: name ?? this.name,
      isLocal: isLocal,
      isMuted: isMuted ?? this.isMuted,
      isSpeaking: isSpeaking ?? this.isSpeaking,
      quality: quality ?? this.quality,
      audioLevel: audioLevel ?? this.audioLevel,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is VoiceParticipant &&
        other.identity == identity &&
        other.name == name &&
        other.isLocal == isLocal &&
        other.isMuted == isMuted &&
        other.isSpeaking == isSpeaking &&
        other.quality == quality &&
        other.audioLevel == audioLevel;
  }

  @override
  int get hashCode =>
      Object.hash(identity, name, isLocal, isMuted, isSpeaking, quality, audioLevel);

  @override
  String toString() =>
      'VoiceParticipant($identity, local: $isLocal, muted: $isMuted, '
      'speaking: $isSpeaking)';
}

/// 语音设备类型。
enum VoiceAudioDeviceKind { input, output }

extension VoiceAudioDeviceKindText on VoiceAudioDeviceKind {
  String get label => this == VoiceAudioDeviceKind.input ? '麦克风' : '扬声器';
}

/// 可枚举的音频设备。
///
/// 设备 ID 由系统/WebRTC 提供，仅在同一台设备上有意义，不写入日志。
class VoiceAudioDevice {
  const VoiceAudioDevice({
    required this.id,
    required this.label,
    required this.kind,
  });

  final String id;
  final String label;
  final VoiceAudioDeviceKind kind;

  /// 下拉框展示名；系统未返回名称时明确标注为默认设备。
  String get displayName {
    if (label.trim().isNotEmpty) {
      return label;
    }
    return kind == VoiceAudioDeviceKind.input ? '未命名麦克风' : '未命名扬声器';
  }

  @override
  bool operator ==(Object other) {
    return other is VoiceAudioDevice &&
        other.id == id &&
        other.label == label &&
        other.kind == kind;
  }

  @override
  int get hashCode => Object.hash(id, label, kind);
}

/// 麦克风采集处理选项（对应 LiveKit `AudioCaptureOptions`）。
///
/// 这些开关只有在平台真实支持时才生效；界面不得把它们描述为“保证改善音质”。
class VoiceAudioProcessingOptions {
  const VoiceAudioProcessingOptions({
    this.noiseSuppression = true,
    this.echoCancellation = true,
    this.autoGainControl = true,
    this.highPassFilter = false,
  });

  final bool noiseSuppression;
  final bool echoCancellation;
  final bool autoGainControl;

  /// 90 Hz 高通滤波（LiveKit 的 `googHighpassFilter`）。
  final bool highPassFilter;

  VoiceAudioProcessingOptions copyWith({
    bool? noiseSuppression,
    bool? echoCancellation,
    bool? autoGainControl,
    bool? highPassFilter,
  }) {
    return VoiceAudioProcessingOptions(
      noiseSuppression: noiseSuppression ?? this.noiseSuppression,
      echoCancellation: echoCancellation ?? this.echoCancellation,
      autoGainControl: autoGainControl ?? this.autoGainControl,
      highPassFilter: highPassFilter ?? this.highPassFilter,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is VoiceAudioProcessingOptions &&
        other.noiseSuppression == noiseSuppression &&
        other.echoCancellation == echoCancellation &&
        other.autoGainControl == autoGainControl &&
        other.highPassFilter == highPassFilter;
  }

  @override
  int get hashCode => Object.hash(
      noiseSuppression, echoCancellation, autoGainControl, highPassFilter);
}

/// 建立媒体连接所需的凭据。
///
/// Token 只在内存中传递，不写入日志；`toString` 由 Object 默认实现提供，
/// 不会输出字段内容。
class VoiceGatewayConnectRequest {
  const VoiceGatewayConnectRequest({
    required this.url,
    required this.token,
    required this.roomName,
    this.iceServers = const <IceServer>[],
  });

  /// `wss://` 信令地址（来自控制平面 Token 响应）。
  final String url;

  /// 短期 LiveKit JWT（默认 600 秒，最长 900 秒）。
  final String token;

  final String roomName;

  /// 仅 STUN 的 ICE 服务器列表；TURN 在 v1 中明确不支持。
  ///
  /// LiveKit 会在 JoinResponse 中返回服务端配置的 ICE 服务器，
  /// 客户端不覆盖时以服务端为准。
  final List<IceServer> iceServers;
}

/// 网关向上层推送的事件。
sealed class VoiceGatewayEvent {
  const VoiceGatewayEvent();
}

/// 连接成功：携带房间快照，用于覆盖本地可能过期的参与者列表。
final class VoiceRoomConnectedEvent extends VoiceGatewayEvent {
  const VoiceRoomConnectedEvent({
    required this.localIdentity,
    required this.participants,
  });

  final String localIdentity;
  final List<VoiceParticipant> participants;
}

/// 有参与者加入。
final class VoiceParticipantJoinedEvent extends VoiceGatewayEvent {
  const VoiceParticipantJoinedEvent(this.participant);

  final VoiceParticipant participant;
}

/// 有参与者离开。
final class VoiceParticipantLeftEvent extends VoiceGatewayEvent {
  const VoiceParticipantLeftEvent(this.identity);

  final String identity;
}

/// 参与者状态变化（静音、说话、网络质量、改名）。
final class VoiceParticipantUpdatedEvent extends VoiceGatewayEvent {
  const VoiceParticipantUpdatedEvent(this.participant);

  final VoiceParticipant participant;
}

/// 当前正在说话的参与者集合（按 LiveKit 排序，已按音量降序）。
final class VoiceActiveSpeakersChangedEvent extends VoiceGatewayEvent {
  const VoiceActiveSpeakersChangedEvent(this.identities);

  final Set<String> identities;
}

/// 屏幕共享画质档位；分辨率固定 16:9，帧率统一 15 fps。
enum VoiceScreenShareQuality {
  p480('480p', 854, 480, 1200000),
  p720('720p', 1280, 720, 2500000),
  p1080('1080p', 1920, 1080, 4000000),
  p2160('4K', 3840, 2160, 12000000);

  const VoiceScreenShareQuality(
    this.label,
    this.width,
    this.height,
    this.maxBitrate,
  );

  final String label;
  final int width;
  final int height;
  final int maxBitrate;

  /// 供设置文件读写的稳定标识；未知值回落到 1080p。
  static VoiceScreenShareQuality fromStorage(Object? value) {
    if (value is String) {
      for (final VoiceScreenShareQuality quality
          in VoiceScreenShareQuality.values) {
        if (quality.name == value) {
          return quality;
        }
      }
    }
    return VoiceScreenShareQuality.p1080;
  }

  VoiceScreenShareOptions get options => VoiceScreenShareOptions(
        width: width,
        height: height,
        maxFrameRate: 15,
        maxBitrate: maxBitrate,
      );
}

/// 屏幕共享画面参数；当前只开放桌面端，移动端明确禁用。
final class VoiceScreenShareOptions {
  const VoiceScreenShareOptions({
    this.width = 1920,
    this.height = 1080,
    this.maxFrameRate = 15,
    this.maxBitrate = 3000000,
  });

  final int width;
  final int height;
  final int maxFrameRate;
  final int maxBitrate;
}

/// 本机屏幕共享状态变化；[track] 是 SDK 视频轨道的不透明引用，供预览控件使用。
final class VoiceScreenShareChangedEvent extends VoiceGatewayEvent {
  const VoiceScreenShareChangedEvent({required this.enabled, this.track});

  final bool enabled;
  final Object? track;
}

/// 远端成员开始/停止共享屏幕；[track] 为 SDK 视频轨道的不透明引用。
final class VoiceRemoteScreenShareEvent extends VoiceGatewayEvent {
  const VoiceRemoteScreenShareEvent({
    required this.identity,
    required this.enabled,
    this.track,
  });

  final String identity;
  final bool enabled;
  final Object? track;
}

/// 远端成员的摄像头画面开启/关闭；直播观看据此渲染广播方画面。
final class VoiceRemoteCameraEvent extends VoiceGatewayEvent {
  const VoiceRemoteCameraEvent({
    required this.identity,
    required this.enabled,
    this.track,
  });

  final String identity;
  final bool enabled;
  final Object? track;
}

/// 传输层阶段变化（重连中 / 已恢复）。
final class VoiceTransportPhaseChangedEvent extends VoiceGatewayEvent {
  const VoiceTransportPhaseChangedEvent(this.phase);

  final VoiceConnectionPhase phase;
}

/// 系统音频设备列表发生变化（插拔耳机、蓝牙切换等）。
final class VoiceAudioDevicesChangedEvent extends VoiceGatewayEvent {
  const VoiceAudioDevicesChangedEvent();
}

/// 收到房间数据通道消息；内容由上层按 topic 解析，网关不信任其语义。
final class VoiceDataReceivedEvent extends VoiceGatewayEvent {
  VoiceDataReceivedEvent({
    required List<int> payload,
    this.topic,
    this.senderIdentity,
  }) : payload = Uint8List.fromList(payload);

  final Uint8List payload;
  final String? topic;
  final String? senderIdentity;
}

/// 连接意外断开（用户主动离开不会触发本事件）。
final class VoiceTransportDisconnectedEvent extends VoiceGatewayEvent {
  const VoiceTransportDisconnectedEvent({this.reason});

  final String? reason;
}
