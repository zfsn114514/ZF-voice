/// 直播媒体会话（FR-10 / AC-19）：观看端订阅渲染 + 推流端采集发布。
///
/// 与语音房间网关解耦：直播房名固定 `live-<id>`，观看令牌仅订阅、推流令牌可发布。
/// 轨道类型以 `Object?` 外露，渲染侧复用 `VoiceScreenView` 的 `VideoTrackRenderer` 判定。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart' as lk;

/// 会话连接状态。
enum LiveMediaState { idle, connecting, connected, error, closed }

/// 推流采集源。
enum LivePublishSource { camera, screen }

/// 观看端会话：订阅主播的音频 + 视频轨道并渲染。
class LiveWatchSession extends ChangeNotifier {
  LiveWatchSession({lk.Room Function()? roomFactory})
      : _roomFactory = roomFactory ?? lk.Room.new;

  final lk.Room Function() _roomFactory;
  lk.Room? _room;
  lk.EventsListener<lk.RoomEvent>? _listener;
  bool _disposed = false;

  LiveMediaState _state = LiveMediaState.idle;
  Object? _videoTrack;
  Object? _audioTrack;
  String? _errorMessage;

  LiveMediaState get state => _state;
  Object? get videoTrack => _videoTrack;
  Object? get audioTrack => _audioTrack;
  String? get errorMessage => _errorMessage;
  bool get hasVideo => _videoTrack != null;

  /// 连接直播房；[url] 为令牌回传的 livekitUrl，[token] 为观众订阅令牌。
  Future<void> connect({required String url, required String token}) async {
    _state = LiveMediaState.connecting;
    _errorMessage = null;
    _notify();
    try {
      final lk.Room room = _roomFactory();
      _room = room;
      _listener = room.createListener();
      _bind(room);
      await room.connect(
        url,
        token,
        connectOptions: const lk.ConnectOptions(autoSubscribe: true),
      );
      if (room.connectionState != lk.ConnectionState.connected) {
        throw const _LiveMediaException('直播房间连接未完成，请稍后重试');
      }
      _snapshotTracks(room);
      _state = LiveMediaState.connected;
    } on Object catch (err) {
      await _teardown();
      _state = LiveMediaState.error;
      _errorMessage = err is _LiveMediaException
          ? err.message
          : '连接直播失败，请检查网络后重试';
    }
    _notify();
  }

  void _bind(lk.Room room) {
    final lk.EventsListener<lk.RoomEvent>? listener = _listener;
    if (listener == null) return;
    listener.on<lk.RoomConnectedEvent>((_) => _snapshotTracks(room));
    listener.on<lk.TrackSubscribedEvent>((lk.TrackSubscribedEvent event) {
      final lk.Track track = event.track;
      if (track is lk.RemoteVideoTrack) {
        _videoTrack = track;
      } else if (track is lk.RemoteAudioTrack) {
        _audioTrack = track;
      }
      _notify();
    });
    listener.on<lk.TrackUnsubscribedEvent>((lk.TrackUnsubscribedEvent event) {
      if (event.publication.kind == lk.TrackType.VIDEO) {
        _videoTrack = null;
      } else {
        _audioTrack = null;
      }
      _notify();
    });
    listener.on<lk.RoomDisconnectedEvent>((_) {
      if (_disposed) return;
      _state = LiveMediaState.closed;
      _notify();
    });
  }

  void _snapshotTracks(lk.Room room) {
    Object? video;
    Object? audio;
    for (final lk.RemoteParticipant participant in room.remoteParticipants.values) {
      for (final lk.RemoteTrackPublication<lk.RemoteVideoTrack> pub
          in participant.videoTrackPublications) {
        if (pub.track != null) video = pub.track;
      }
      for (final lk.RemoteTrackPublication<lk.RemoteAudioTrack> pub
          in participant.audioTrackPublications) {
        if (pub.track != null) audio = pub.track;
      }
    }
    _videoTrack = video;
    _audioTrack = audio;
  }

  Future<void> disconnect() async {
    await _teardown();
    _state = LiveMediaState.closed;
    _notify();
  }

  Future<void> _teardown() async {
    _listener?.dispose();
    _listener = null;
    final lk.Room? room = _room;
    _room = null;
    if (room != null) {
      try {
        await room.disconnect();
      } catch (_) {
        // 断开阶段异常忽略，资源统一释放。
      }
    }
    _videoTrack = null;
    _audioTrack = null;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_teardown());
    super.dispose();
  }
}

/// 推流端会话：麦克风 + 摄像头 / 屏幕共享发布到 `live-<id>` 房间。
class LivePublishSession extends ChangeNotifier {
  LivePublishSession({lk.Room Function()? roomFactory})
      : _roomFactory = roomFactory ?? lk.Room.new;

  final lk.Room Function() _roomFactory;
  lk.Room? _room;
  lk.EventsListener<lk.RoomEvent>? _listener;
  bool _disposed = false;

  LiveMediaState _state = LiveMediaState.idle;
  bool _micPublished = false;
  bool _videoPublished = false;
  LivePublishSource _source = LivePublishSource.camera;
  String? _errorMessage;

  LiveMediaState get state => _state;
  bool get micPublished => _micPublished;
  bool get videoPublished => _videoPublished;
  LivePublishSource get source => _source;
  String? get errorMessage => _errorMessage;

  /// 连接推流房；[token] 为发布令牌。
  Future<void> connect({
    required String url,
    required String token,
    required LivePublishSource source,
  }) async {
    _source = source;
    _state = LiveMediaState.connecting;
    _errorMessage = null;
    _notify();
    try {
      final lk.Room room = _roomFactory();
      _room = room;
      _listener = room.createListener();
      await room.connect(
        url,
        token,
        connectOptions: const lk.ConnectOptions(autoSubscribe: false),
      );
      if (room.connectionState != lk.ConnectionState.connected) {
        throw const _LiveMediaException('直播推流房间连接未完成，请稍后重试');
      }
      _state = LiveMediaState.connected;
    } on Object catch (err) {
      await _teardown();
      _state = LiveMediaState.error;
      _errorMessage = err is _LiveMediaException
          ? err.message
          : '推流房间连接失败，请检查网络后重试';
    }
    _notify();
  }

  /// 发布麦克风。
  Future<void> publishMic() async {
    final lk.LocalParticipant? local = _room?.localParticipant;
    if (local == null) throw const _LiveMediaException('尚未连接推流房间');
    await local.setMicrophoneEnabled(true);
    _micPublished = true;
    _notify();
  }

  /// 按所选源发布视频（摄像头或屏幕共享）。
  Future<void> publishVideo({
    required LiveQualitySpec spec,
  }) async {
    final lk.LocalParticipant? local = _room?.localParticipant;
    if (local == null) throw const _LiveMediaException('尚未连接推流房间');
    if (_source == LivePublishSource.screen) {
      await local.setScreenShareEnabled(
        true,
        screenShareCaptureOptions: lk.ScreenShareCaptureOptions(
          maxFrameRate: spec.fps.toDouble(),
          params: lk.VideoParameters(
            dimensions: lk.VideoDimensions(spec.width, spec.height),
            encoding: lk.VideoEncoding(
              maxFramerate: spec.fps,
              maxBitrate: spec.videoBitrate,
            ),
          ),
        ),
      );
    } else {
      await local.setCameraEnabled(true);
    }
    _videoPublished = true;
    _notify();
  }

  /// 停止采集并断开房间；结束直播 / 心跳三次失败时调用。
  Future<void> stop() async {
    final lk.LocalParticipant? local = _room?.localParticipant;
    if (local != null) {
      try {
        await local.setMicrophoneEnabled(false);
        if (_source == LivePublishSource.screen) {
          await local.setScreenShareEnabled(false);
        } else {
          await local.setCameraEnabled(false);
        }
      } catch (_) {
        // 停止阶段异常忽略，房间断开由 _teardown 兜底。
      }
    }
    await _teardown();
    _state = LiveMediaState.closed;
    _notify();
  }

  Future<void> _teardown() async {
    _listener?.dispose();
    _listener = null;
    final lk.Room? room = _room;
    _room = null;
    if (room != null) {
      try {
        await room.disconnect();
      } catch (_) {}
    }
    _micPublished = false;
    _videoPublished = false;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_teardown());
    super.dispose();
  }
}

/// 推流编码规格（与档位选择对齐，避免会话层直接依赖 UI 策略）。
class LiveQualitySpec {
  const LiveQualitySpec({
    required this.width,
    required this.height,
    required this.fps,
    required this.videoBitrate,
    required this.audioBitrate,
  });

  final int width;
  final int height;
  final int fps;
  final int videoBitrate;
  final int audioBitrate;
}

class _LiveMediaException implements Exception {
  const _LiveMediaException(this.message);
  final String message;
  @override
  String toString() => message;
}
