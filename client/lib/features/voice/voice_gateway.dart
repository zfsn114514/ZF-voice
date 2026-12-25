/// 语音房间网关：LiveKit 适配器与测试替身共同实现的传输抽象。
library;

import 'package:zfvoice_client/core/errors.dart' show redactSensitive;
import 'package:zfvoice_client/features/voice/voice_models.dart';

/// 网关操作失败（已脱敏，可安全展示）。
class VoiceGatewayFailure implements Exception {
  VoiceGatewayFailure(this.kind, String message) : message = redactSensitive(message);

  final VoiceFailureKind kind;
  final String message;

  @override
  String toString() => 'VoiceGatewayFailure(${kind.name})';
}

/// 可替换的语音传输层。
///
/// 控制器只依赖本接口；真实实现为 `LiveKitVoiceGateway`，
/// 测试使用内存假实现，从而在不加载原生 WebRTC 的情况下验证状态机。
abstract class VoiceRoomGateway {
  /// 运行时事件流（连接成功、参与者变化、重连、断开）。
  ///
  /// [connect] 失败通过抛出 [VoiceGatewayFailure] 上报，不在事件流里重复。
  Stream<VoiceGatewayEvent> get events;

  /// 建立连接；失败时抛出 [VoiceGatewayFailure]。
  Future<void> connect(VoiceGatewayConnectRequest request);

  /// 主动断开；实现必须保证幂等。
  Future<void> disconnect();

  /// 开关本地麦克风；失败时抛出 [VoiceGatewayFailure]。
  Future<void> setMicrophoneEnabled(bool enabled);

  /// 是否支持切换扬声器（当前仅桌面端）。
  bool get supportsOutputSelection;

  /// 枚举系统音频设备；失败时抛出 [VoiceGatewayFailure]。
  Future<List<VoiceAudioDevice>> listAudioDevices(VoiceAudioDeviceKind kind);

  /// 切换音频设备；失败或平台不支持时抛出 [VoiceGatewayFailure]。
  Future<void> selectAudioDevice(VoiceAudioDevice device);

  /// 应用麦克风处理选项；已在采集时会重启采集轨道，可能造成极短中断。
  Future<void> applyAudioProcessing(VoiceAudioProcessingOptions options);

  /// 释放底层资源；实现必须保证幂等。
  Future<void> dispose();
}