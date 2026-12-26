/// 引导 / 同步控制器（spec 2.7 / M2）：
///
/// - 登录后（或匿名启动）拉取站点 bootstrap，频道列表写入本地缓存；
/// - 失败时保留缓存渲染，顶部「同步暂不可用」，按 1s→2s→4s→8s 退避重试；
/// - 401 不自动重试，回调 [onUnauthorized] 由认证层清会话；
/// - 同步状态：上次同步时间、待重试条数、手动重试。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/errors.dart';
import '../channels/channel_models.dart';
import 'bootstrap_api.dart';

enum BootstrapStatus { idle, loading, ok, failed }

class BootstrapController extends ChangeNotifier {
  BootstrapController({
    required BootstrapApi api,
    ChannelsCache? cache,
    this.onUnauthorized,
  })  : _api = api,
        _cache = cache ?? InMemoryChannelsCache();

  final BootstrapApi _api;
  final ChannelsCache _cache;

  /// 401 回调：认证层清会话并弹内部登录面板（本地频道 / 聊天缓存保留）。
  final VoidCallback? onUnauthorized;

  List<ChannelSummary> _channels = const <ChannelSummary>[];
  Map<String, Object?> _settings = const <String, Object?>{};
  Map<String, Object?> _capabilities = const <String, Object?>{};
  BootstrapStatus _status = BootstrapStatus.idle;
  DateTime? _lastSyncedAt;
  int _pendingRetries = 0;
  AppError? _error;
  String? _token;
  Timer? _timer;

  /// 退避档位：1s → 2s → 4s → 8s，之后保持 8s。
  static const List<Duration> _backoff = <Duration>[
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
  ];

  List<ChannelSummary> get channels => List<ChannelSummary>.unmodifiable(_channels);
  Map<String, Object?> get settings => Map<String, Object?>.unmodifiable(_settings);
  Map<String, Object?> get capabilities => Map<String, Object?>.unmodifiable(_capabilities);
  BootstrapStatus get status => _status;
  DateTime? get lastSyncedAt => _lastSyncedAt;
  int get pendingRetries => _pendingRetries;
  String? get errorText => _error?.safeMessage;
  bool get hasError => _status == BootstrapStatus.failed;

  /// 启动时先读本地缓存，避免冷启动白屏。
  Future<void> loadCache() async {
    _channels = await _cache.load();
    notifyListeners();
  }

  /// 拉取站点引导；[token] 为当前 Bearer，未登录传 null。
  Future<void> sync({String? token}) async {
    _token = token;
    _timer?.cancel();
    _status = BootstrapStatus.loading;
    notifyListeners();
    try {
      final BootstrapResult result = await _api.fetch(token: token);
      await _cache.saveAll(result.channels);
      _channels = result.channels;
      _settings = result.settings;
      _capabilities = result.capabilities;
      _lastSyncedAt = result.fetchedAt;
      _pendingRetries = 0;
      _error = null;
      _status = BootstrapStatus.ok;
    } on BootstrapUnauthorized catch (err) {
      _error = err;
      _status = BootstrapStatus.failed;
      notifyListeners();
      onUnauthorized?.call();
      return;
    } on AppError catch (err) {
      _error = err;
      _pendingRetries += 1;
      _status = BootstrapStatus.failed;
      _scheduleRetry();
    } on Object catch (err) {
      _error = AppError.fromUnknown(err);
      _pendingRetries += 1;
      _status = BootstrapStatus.failed;
      _scheduleRetry();
    }
    notifyListeners();
  }

  /// 手动重试：取消退避定时器，立即重新拉取。
  Future<void> retryNow() => sync(token: _token);

  void _scheduleRetry() {
    final int index = (_pendingRetries - 1).clamp(0, _backoff.length - 1);
    final Duration delay = _backoff[index];
    _timer?.cancel();
    _timer = Timer(delay, () {
      unawaited(sync(token: _token));
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
