/// 加入/离开提示音播放器。
///
/// 提示音只影响本机，不进入 LiveKit 媒体轨道；播放失败必须静默降级，
/// 不能因为系统音频设备异常影响加入房间或通话。
library;

import 'dart:async';

import 'package:audioplayers/audioplayers.dart';

/// 可替换的提示音播放器；界面测试注入 [SilentVoiceSoundPlayer]。
abstract class VoiceSoundPlayer {
  Future<void> playJoin();

  Future<void> playLeave();

  Future<void> dispose();
}

/// 使用 `audioplayers` 播放打包在 `assets/audio/` 下的短音效。
class AssetVoiceSoundPlayer implements VoiceSoundPlayer {
  AssetVoiceSoundPlayer();

  AudioPlayer? _player;
  bool _configured = false;
  bool _disposed = false;

  static const String joinAsset = 'audio/voice_join.wav';
  static const String leaveAsset = 'audio/voice_leave.wav';

  Future<AudioPlayer?> _ensurePlayer() async {
    if (_disposed) {
      return null;
    }
    AudioPlayer? player = _player;
    if (player == null) {
      player = AudioPlayer();
      _player = player;
    }
    if (!_configured) {
      // 播完即停止，避免短音效长期占用原生播放器资源。
      await player.setReleaseMode(ReleaseMode.stop);
      _configured = true;
    }
    return player;
  }

  Future<void> _play(String asset) async {
    try {
      final AudioPlayer? player = await _ensurePlayer();
      if (player == null) {
        return;
      }
      await player.stop();
      await player.play(AssetSource(asset));
    } catch (_) {
      // 无音频设备、插件不可用或资源缺失时静默降级。
    }
  }

  @override
  Future<void> playJoin() => _play(joinAsset);

  @override
  Future<void> playLeave() => _play(leaveAsset);

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    final AudioPlayer? player = _player;
    _player = null;
    if (player != null) {
      try {
        await player.dispose();
      } catch (_) {
        // 释放失败不影响界面退出。
      }
    }
  }
}

/// 把语音控制器状态变化归约为“有人加入/离开”的提示音。
///
/// 首次连接快照和重连恢复只建立基线，不播放提示音；只有连接稳定后
/// 远端成员集合的实际增减才触发播放。
class VoicePresenceSoundTracker {
  VoicePresenceSoundTracker(this._player);

  final VoiceSoundPlayer _player;
  final Set<String> _known = <String>{};
  bool _armed = false;

  void update({
    required bool inRoom,
    required bool reconnecting,
    required Iterable<String> remoteIdentities,
    required bool soundsEnabled,
  }) {
    if (!inRoom) {
      _known.clear();
      _armed = false;
      return;
    }
    if (reconnecting) {
      _armed = false;
      return;
    }
    final Set<String> current = remoteIdentities.toSet();
    if (!_armed) {
      _known
        ..clear()
        ..addAll(current);
      _armed = true;
      return;
    }
    final bool joined = current.difference(_known).isNotEmpty;
    final bool left = _known.difference(current).isNotEmpty;
    _known
      ..clear()
      ..addAll(current);
    if (!soundsEnabled) {
      return;
    }
    if (joined) {
      unawaited(_player.playJoin());
    } else if (left) {
      unawaited(_player.playLeave());
    }
  }
}

/// 不发声实现：用于 Widget 测试或明确关闭提示音的场景。
class SilentVoiceSoundPlayer implements VoiceSoundPlayer {
  @override
  Future<void> playJoin() async {}

  @override
  Future<void> playLeave() async {}

  @override
  Future<void> dispose() async {}
}