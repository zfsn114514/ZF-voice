/// 语音门限判定纯函数测试（FR-07）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/room/voice_gate.dart';

void main() {
  group('VoiceGate', () {
    test('门限钳制到 0..1', () {
      expect(VoiceGate.clampThreshold(-0.5), 0.0);
      expect(VoiceGate.clampThreshold(1.5), 1.0);
      expect(VoiceGate.clampThreshold(0.25), 0.25);
    });

    test('电平达到门限判定为说话', () {
      expect(VoiceGate.isVoiceDetected(0.5, 0.25), isTrue);
      expect(VoiceGate.isVoiceDetected(0.25, 0.25), isTrue);
      expect(VoiceGate.isVoiceDetected(0.1, 0.25), isFalse);
    });

    test('电平为 0（SDK 未上报）不计为说话', () {
      expect(VoiceGate.isVoiceDetected(0, 0.0), isFalse);
    });

    test('说话方式枚举与文案', () {
      expect(VoiceActivationMode.voiceActivation.label, '语音激活');
      expect(VoiceActivationMode.pushToTalk.label, '按键通话');
    });
  });
}
