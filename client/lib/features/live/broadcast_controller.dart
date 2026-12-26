/// 开播控制器（FR-10 / AC-19）：登记开播、取推流令牌、30s 心跳、失败累计自动结束。
///
/// 媒体采集（摄像头 / 屏幕）与 LiveKit 发布轨道由语音网关链路负责，本控制器只维护
/// 站点登记状态、心跳保活与结束登记；心跳连续失败达到阈值（3 次 ≈ 90 秒）自动结束。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/errors.dart';
import 'live_api.dart';
import 'live_policy.dart';

/// 主播侧状态。
enum BroadcastState { idle, starting, live, ending, ended, failed }

class BroadcastController extends ChangeNotifier {
  BroadcastController({
    required LiveApi api,
    Timer Function(Duration duration, void Function() callback)? timerFactory,
  })  : _api = api,
        _timerFactory = timerFactory ?? Timer.new;

  final LiveApi _api;
  final Timer Function(Duration, void Function()) _timerFactory;

  Timer? _heartbeatTimer;
  bool _disposed = false;

  BroadcastState _state = BroadcastState.idle;
  String? _liveId;
  String? _room;
  String? _title;
  LiveQuality _quality = LivePolicy.defaultQuality;
  LiveCredentials? _publishCredentials;
  int _heartbeatFailures = 0;
  bool _autoEnded = false;
  String? _lastError;
  String? _notice;

  BroadcastState get state => _state;
  String? get liveId => _liveId;
  String? get room => _room;
  String? get title => _title;
  LiveQuality get quality => _quality;
  LiveCredentials? get publishCredentials => _publishCredentials;
  int get heartbeatFailures => _heartbeatFailures;
  bool get autoEnded => _autoEnded;
  String? get lastError => _lastError;
  String? get notice => _notice;
  bool get isLive => _state == BroadcastState.live;

  /// 校验标题；null 表示通过。
  String? validateTitle(String? raw) => LivePolicy.validateTitle(raw);

  /// 开播：本地校验标题 → 登记 → 取推流令牌 → 启动心跳。
  Future<void> start({
    required String title,
    String? channelId,
    LiveQuality? quality,
  }) async {
    final String? reason = validateTitle(title);
    if (reason != null) {
      _fail(reason);
      throw ApiFailure(code: 'bad_request', message: reason);
    }
    _state = BroadcastState.starting;
    _lastError = null;
    _autoEnded = false;
    _notify();

    try {
      final LiveCredentials started = await _api.startBroadcast(
        title: title.trim(),
        channelId: channelId,
      );
      if (started.room.isEmpty) {
        throw const ApiFailure(code: 'protocol', message: '开播响应缺少房间名');
      }
      final LiveCredentials publish = await _api.publishToken(liveRoom: started.room);
      _liveId = started.token.isEmpty ? started.room.replaceFirst('live-', '') : started.room;
      _room = started.room;
      _title = title.trim();
      _quality = quality ?? LivePolicy.defaultQuality;
      _publishCredentials = publish;
      _heartbeatFailures = 0;
      _state = BroadcastState.live;
      _startHeartbeat();
    } on Object {
      // 登记成功但令牌/后续失败时，尽量回滚站点登记，避免残留脏直播行。
      if (_liveId != null) {
        await _safeEnd(_liveId!);
      }
      rethrow;
    } finally {
      _notify();
    }
  }

  /// 手动结束直播；失败保留状态并记录错误。
  Future<void> end() async {
    if (_liveId == null) return;
    _state = BroadcastState.ending;
    _stopHeartbeat();
    _notify();
    await _safeEnd(_liveId!);
    _reset();
    _notice = '直播已结束';
    _notify();
  }

  /// 心跳 tick（定时器触发；测试可直接调用）。成功清零失败计数；失败累计到阈值自动结束。
  Future<void> heartbeatOnce() async {
    if (_state != BroadcastState.live || _liveId == null) return;
    try {
      await _api.heartbeat(_liveId!);
      _heartbeatFailures = 0;
      _lastError = null;
    } on ApiFailure catch (err) {
      _heartbeatFailures += 1;
      _lastError = err.safeMessage;
      if (_heartbeatFailures >= LivePolicy.maxHeartbeatFailures) {
        await _autoEnd();
      }
    } on Object {
      _heartbeatFailures += 1;
      _lastError = '心跳上报失败';
      if (_heartbeatFailures >= LivePolicy.maxHeartbeatFailures) {
        await _autoEnd();
      }
    }
    _notify();
  }

  void _startHeartbeat() {
    _stopHeartbeat();
    _heartbeatTimer = _timerFactory(LivePolicy.heartbeatInterval, _onHeartbeatTick);
  }

  void _onHeartbeatTick() {
    unawaited(heartbeatOnce());
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  Future<void> _autoEnd() async {
    _stopHeartbeat();
    await _safeEnd(_liveId!);
    _autoEnded = true;
    _state = BroadcastState.ended;
    _notice = '心跳连续 ${LivePolicy.maxHeartbeatFailures} 次失败，直播已自动结束';
  }

  Future<void> _safeEnd(String liveId) async {
    try {
      await _api.endBroadcast(liveId);
    } on ApiFailure catch (err) {
      _lastError = err.safeMessage;
    } on Object {
      _lastError = '结束直播失败';
    }
  }

  void _fail(String message) {
    _state = BroadcastState.failed;
    _lastError = message;
    _notify();
  }

  void _reset() {
    _stopHeartbeat();
    _liveId = null;
    _room = null;
    _title = null;
    _publishCredentials = null;
    _heartbeatFailures = 0;
    _state = BroadcastState.idle;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _stopHeartbeat();
    super.dispose();
  }
}
