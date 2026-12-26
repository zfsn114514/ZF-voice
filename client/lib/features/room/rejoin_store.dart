/// 房间本地偏好持久化：自动回房（上次频道 + 开关）、门限、说话方式。
///
/// 只存频道 ID 与本机偏好，不存令牌；读取失败按默认值处理。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'voice_gate.dart';

@immutable
class RejoinPreference {
  const RejoinPreference({
    this.enabled = true,
    this.lastChannelId,
    this.noiseGateThreshold = 0.25,
    this.mode = VoiceActivationMode.voiceActivation,
  });

  final bool enabled;
  final String? lastChannelId;

  /// 本地软件门限（0..1）。
  final double noiseGateThreshold;

  final VoiceActivationMode mode;

  RejoinPreference copyWith({
    bool? enabled,
    String? lastChannelId,
    double? noiseGateThreshold,
    VoiceActivationMode? mode,
  }) =>
      RejoinPreference(
        enabled: enabled ?? this.enabled,
        lastChannelId: lastChannelId ?? this.lastChannelId,
        noiseGateThreshold: noiseGateThreshold ?? this.noiseGateThreshold,
        mode: mode ?? this.mode,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'enabled': enabled,
        'lastChannelId': lastChannelId,
        'noiseGateThreshold': noiseGateThreshold,
        'mode': mode.name,
      };

  factory RejoinPreference.fromJson(Map<String, Object?> json) {
    final Object? modeRaw = json['mode'];
    final VoiceActivationMode mode = modeRaw == 'pushToTalk'
        ? VoiceActivationMode.pushToTalk
        : VoiceActivationMode.voiceActivation;
    final Object? threshold = json['noiseGateThreshold'];
    return RejoinPreference(
      enabled: json['enabled'] != false,
      lastChannelId: json['lastChannelId']?.toString(),
      noiseGateThreshold: threshold is num ? threshold.toDouble() : 0.25,
      mode: mode,
    );
  }
}

abstract class RejoinStore {
  Future<RejoinPreference> load();
  Future<void> save(RejoinPreference preference);
}

/// 写入应用支持目录下的 `voice_preferences.json`；IO 错误按默认值处理。
class FileRejoinStore implements RejoinStore {
  FileRejoinStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  static const String fileName = 'voice_preferences.json';

  Future<File> _file() async {
    final Directory directory = await _directoryProvider();
    return File('${directory.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<RejoinPreference> load() async {
    try {
      final File file = await _file();
      if (!await file.exists()) return const RejoinPreference();
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, Object?>) return const RejoinPreference();
      return RejoinPreference.fromJson(decoded);
    } catch (_) {
      return const RejoinPreference();
    }
  }

  @override
  Future<void> save(RejoinPreference preference) async {
    try {
      final File file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(preference.toJson()), flush: true);
    } catch (_) {
      // 偏好持久化尽力而为，失败不影响进房。
    }
  }
}

/// 内存实现，供测试使用。
class InMemoryRejoinStore implements RejoinStore {
  InMemoryRejoinStore([RejoinPreference preference = const RejoinPreference()])
      : _preference = preference;

  RejoinPreference _preference;

  @override
  Future<RejoinPreference> load() async => _preference;

  @override
  Future<void> save(RejoinPreference preference) async =>
      _preference = preference;
}
