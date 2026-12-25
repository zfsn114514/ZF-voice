/// 语音设置持久化测试：JSON 往返、文件读写与损坏文件降级。
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';

void main() {
  group('VoiceSettings', () {
    test('JSON 往返保留处理开关、设备与 PTT 绑定', () {
      final VoiceSettings source = VoiceSettings(
        processing: VoiceAudioProcessingOptions(
          noiseSuppression: false,
          echoCancellation: true,
          autoGainControl: false,
          highPassFilter: true,
        ),
        inputDeviceId: 'mic-2',
        outputDeviceId: 'spk-1',
        pttEnabled: true,
        pttKeyId: LogicalKeyboardKey.f8.keyId,
        pttKeyLabel: 'F8',
        participantVolumes: <String, double>{
          'remote-1': 0.45,
          'remote-2': 2,
        },
        soundsEnabled: false,
        screenShareQuality: VoiceScreenShareQuality.p2160,
      );

      final VoiceSettings restored = VoiceSettings.fromJson(source.toJson());

      expect(restored.processing, source.processing);
      expect(restored.inputDeviceId, 'mic-2');
      expect(restored.outputDeviceId, 'spk-1');
      expect(restored.pttEnabled, isTrue);
      expect(restored.pttKey, LogicalKeyboardKey.f8);
      expect(restored.pttKeyLabel, 'F8');
      expect(restored.participantVolumes, <String, double>{
        'remote-1': 0.45,
        'remote-2': 2,
      });
      expect(restored.soundsEnabled, isFalse);
      expect(restored.screenShareQuality, VoiceScreenShareQuality.p2160);
    });

    test('屏幕共享画质映射分辨率与码率，未知值回落 1080p', () {
      expect(VoiceScreenShareQuality.p480.options.width, 854);
      expect(VoiceScreenShareQuality.p720.options.height, 720);
      expect(VoiceScreenShareQuality.p1080.options.maxBitrate, 4000000);
      expect(VoiceScreenShareQuality.p2160.options.width, 3840);
      expect(
        VoiceScreenShareQuality.fromStorage('unknown'),
        VoiceScreenShareQuality.p1080,
      );
    });

    test('缺失或非法字段回落到默认值', () {
      final VoiceSettings restored = VoiceSettings.fromJson(
        <String, Object?>{
          'processing': <String, Object?>{'noiseSuppression': 'bad'},
          'pttKeyId': '70',
          'participantVolumes': <Object?, Object?>{
            'remote-1': 'loud',
            'remote-2': -3,
            'remote-3': 9,
            '': 1,
            1: 0.5,
          },
        },
      );

      expect(restored.processing, const VoiceAudioProcessingOptions());
      expect(restored.inputDeviceId, isNull);
      expect(restored.pttEnabled, isFalse);
      expect(restored.pttKeyId, isNull);
      expect(restored.pttKey, isNull);
      expect(restored.participantVolumes, <String, double>{
        'remote-2': 0,
        'remote-3': 2,
      });
      expect(restored.screenShareQuality, VoiceScreenShareQuality.p1080);
    });
  });

  group('FileVoiceSettingsStore', () {
    late Directory directory;
    late FileVoiceSettingsStore store;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('zfvoice-settings-');
      store = FileVoiceSettingsStore(
        directoryProvider: () async => directory,
      );
    });

    tearDown(() async {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    test('保存后可读回，未保存时返回 null', () async {
      expect(await store.load(), isNull);

      final VoiceSettings settings = VoiceSettings(
        processing: VoiceAudioProcessingOptions(noiseSuppression: false),
        inputDeviceId: 'mic-1',
        pttEnabled: true,
        pttKeyId: LogicalKeyboardKey.f8.keyId,
        pttKeyLabel: 'F8',
      );
      await store.save(settings);

      final VoiceSettings? restored = await store.load();
      expect(restored, isNotNull);
      expect(restored!.processing.noiseSuppression, isFalse);
      expect(restored.inputDeviceId, 'mic-1');
      expect(restored.pttEnabled, isTrue);
      expect(restored.pttKey, LogicalKeyboardKey.f8);
    });

    test('损坏 JSON 按无设置处理', () async {
      final File file = File(
          '${directory.path}${Platform.pathSeparator}${FileVoiceSettingsStore.fileName}');
      await file.writeAsString('{not-json');

      expect(await store.load(), isNull);
    });
  });
}
