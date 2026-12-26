/// 语音门限判定（纯函数，便于单测）。
///
/// 说明：livekit_client 2.3.3 不暴露原生噪声门限参数，这里的门限是本地软件门限——
/// 电平来自 SDK 上报的参与者 `audioLevel`；原生降噪 / 回声消除 / AGC 由采集选项控制。
library;

import 'dart:math' as math;

/// 说话方式：语音激活（VAD）或按键通话（PTT）。
enum VoiceActivationMode { voiceActivation, pushToTalk }

extension VoiceActivationModeText on VoiceActivationMode {
  String get label =>
      this == VoiceActivationMode.voiceActivation ? '语音激活' : '按键通话';
}

abstract final class VoiceGate {
  /// 门限合法区间 0..1。
  static double clampThreshold(double value) =>
      value.clamp(0.0, 1.0).toDouble();

  /// 电平达到门限即判定为有人说话；电平为 0（SDK 未上报）时不计为说话。
  static bool isVoiceDetected(double level, double threshold) {
    final double t = clampThreshold(threshold);
    return level > 0 && level >= t;
  }

  /// 平滑电平（可选的短时平均占位；当前直接返回原值）。
  static double smooth(double previous, double current, {double alpha = 0.6}) {
    final double a = math.min(1.0, math.max(0.0, alpha));
    return previous * (1 - a) + current * a;
  }
}
