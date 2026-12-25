/// 语音本地设置：设备选择、采集处理开关与 PTT 绑定的持久化。
///
/// 设置只保存在本机，不进入控制平面契约（`API_CONTRACT.md` 明确设备本地设置
/// 不参与跨设备同步）。读取/写入失败按“无设置”处理，不能阻塞语音连接。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:path_provider/path_provider.dart';

import 'package:zfvoice_client/features/voice/voice_models.dart';

/// 一份可持久化的语音设置快照。
class VoiceSettings {
  const VoiceSettings({
    this.processing = const VoiceAudioProcessingOptions(),
    this.inputDeviceId,
    this.outputDeviceId,
    this.pttEnabled = false,
    this.pttKeyId,
    this.pttKeyLabel,
    this.participantVolumes = const <String, double>{},
    this.soundsEnabled = true,
    this.screenShareQuality = VoiceScreenShareQuality.p1080,
  });

  final VoiceAudioProcessingOptions processing;
  final String? inputDeviceId;
  final String? outputDeviceId;
  final bool pttEnabled;
  final int? pttKeyId;
  final String? pttKeyLabel;

  /// 远端成员音量偏好（identity → 0.0–2.0）；未记录的成员按 1.0 播放。
  final Map<String, double> participantVolumes;

  /// 是否播放成员加入/离开提示音。
  final bool soundsEnabled;

  /// 屏幕共享画质；共享开始后不可切换。
  final VoiceScreenShareQuality screenShareQuality;

  VoiceSettings copyWith({
    VoiceAudioProcessingOptions? processing,
    String? inputDeviceId,
    String? outputDeviceId,
    bool? pttEnabled,
    int? pttKeyId,
    String? pttKeyLabel,
    Map<String, double>? participantVolumes,
    bool? soundsEnabled,
    VoiceScreenShareQuality? screenShareQuality,
    bool clearInputDevice = false,
    bool clearOutputDevice = false,
    bool clearPttKey = false,
  }) {
    return VoiceSettings(
      processing: processing ?? this.processing,
      inputDeviceId:
          clearInputDevice ? null : (inputDeviceId ?? this.inputDeviceId),
      outputDeviceId:
          clearOutputDevice ? null : (outputDeviceId ?? this.outputDeviceId),
      pttEnabled: pttEnabled ?? this.pttEnabled,
      pttKeyId: clearPttKey ? null : (pttKeyId ?? this.pttKeyId),
      pttKeyLabel: clearPttKey ? null : (pttKeyLabel ?? this.pttKeyLabel),
      participantVolumes: participantVolumes ?? this.participantVolumes,
      soundsEnabled: soundsEnabled ?? this.soundsEnabled,
      screenShareQuality: screenShareQuality ?? this.screenShareQuality,
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'version': 1,
      'processing': <String, Object?>{
        'noiseSuppression': processing.noiseSuppression,
        'echoCancellation': processing.echoCancellation,
        'autoGainControl': processing.autoGainControl,
        'highPassFilter': processing.highPassFilter,
      },
      'inputDeviceId': inputDeviceId,
      'outputDeviceId': outputDeviceId,
      'pttEnabled': pttEnabled,
      'pttKeyId': pttKeyId,
      'pttKeyLabel': pttKeyLabel,
      'participantVolumes': participantVolumes,
      'soundsEnabled': soundsEnabled,
      'screenShareQuality': screenShareQuality.name,
    };
  }

  static VoiceSettings fromJson(Map<String, Object?> json) {
    final Object? rawProcessing = json['processing'];
    final Map<String, Object?> processing = rawProcessing is Map
        ? rawProcessing.cast<String, Object?>()
        : const <String, Object?>{};
    bool readBool(String key, bool fallback) {
      final Object? value = processing[key];
      return value is bool ? value : fallback;
    }

    final Object? keyId = json['pttKeyId'];
    final Object? keyLabel = json['pttKeyLabel'];
    final Object? rawVolumes = json['participantVolumes'];
    final Map<String, double> participantVolumes = <String, double>{};
    if (rawVolumes is Map) {
      for (final MapEntry<Object?, Object?> entry in rawVolumes.entries) {
        final Object? identity = entry.key;
        final Object? volume = entry.value;
        if (identity is! String ||
            identity.trim().isEmpty ||
            volume is! num ||
            !volume.isFinite) {
          continue;
        }
        participantVolumes[identity] =
            volume.toDouble().clamp(0.0, 2.0).toDouble();
      }
    }
    return VoiceSettings(
      processing: VoiceAudioProcessingOptions(
        noiseSuppression: readBool('noiseSuppression', true),
        echoCancellation: readBool('echoCancellation', true),
        autoGainControl: readBool('autoGainControl', true),
        highPassFilter: readBool('highPassFilter', false),
      ),
      inputDeviceId: _readString(json['inputDeviceId']),
      outputDeviceId: _readString(json['outputDeviceId']),
      pttEnabled: json['pttEnabled'] == true,
      pttKeyId: keyId is int ? keyId : null,
      pttKeyLabel: _readString(keyLabel),
      participantVolumes: Map<String, double>.unmodifiable(participantVolumes),
      soundsEnabled: json['soundsEnabled'] != false,
      screenShareQuality:
          VoiceScreenShareQuality.fromStorage(json['screenShareQuality']),
    );
  }

  /// 把持久化的 keyId 还原为 Flutter 逻辑按键；未知按键返回 null。
  LogicalKeyboardKey? get pttKey {
    final int? id = pttKeyId;
    if (id == null) {
      return null;
    }
    return LogicalKeyboardKey.findKeyByKeyId(id);
  }

  static String? _readString(Object? value) {
    if (value is! String) {
      return null;
    }
    final String trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}

/// 语音设置存储抽象；测试注入内存实现，生产使用文件实现。
abstract class VoiceSettingsStore {
  Future<VoiceSettings?> load();

  Future<void> save(VoiceSettings settings);
}

/// 把设置写入应用支持目录下的 `voice_settings.json`。
///
/// 任何 IO/解析错误都按“无设置”处理：语音功能优先，设置损坏不应阻塞加入房间。
class FileVoiceSettingsStore implements VoiceSettingsStore {
  FileVoiceSettingsStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  static const String fileName = 'voice_settings.json';

  Future<File> _file() async {
    final Directory directory = await _directoryProvider();
    return File('${directory.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<VoiceSettings?> load() async {
    try {
      final File file = await _file();
      if (!await file.exists()) {
        return null;
      }
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) {
        return null;
      }
      return VoiceSettings.fromJson(decoded.cast<String, Object?>());
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> save(VoiceSettings settings) async {
    try {
      final File file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(settings.toJson()), flush: true);
    } catch (_) {
      // 设置持久化是尽力而为，失败不改变当前会话状态。
    }
  }
}
