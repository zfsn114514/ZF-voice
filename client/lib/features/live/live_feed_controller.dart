/// 直播广场控制器（FR-10 / AC-19）：匿名列表、自动刷新、手动刷新、搜索、直播中优先。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/errors.dart';
import 'live_api.dart';
import 'live_policy.dart';

class LiveFeedController extends ChangeNotifier {
  LiveFeedController({
    required LiveApi api,
    Timer Function(Duration duration, void Function() callback)? timerFactory,
    Duration refreshInterval = const Duration(seconds: 9),
  })  : _api = api,
        _timerFactory = timerFactory ?? Timer.new,
        _refreshInterval = refreshInterval;

  final LiveApi _api;
  final Timer Function(Duration, void Function()) _timerFactory;
  final Duration _refreshInterval;

  Timer? _autoTimer;
  bool _disposed = false;

  List<LiveStreamSummary> _items = <LiveStreamSummary>[];
  String _query = '';
  bool _loading = false;
  String? _lastError;

  List<LiveStreamSummary> get items => List<LiveStreamSummary>.unmodifiable(_items);
  bool get loading => _loading;
  String? get lastError => _lastError;
  String get query => _query;

  /// 已过滤 + 排序后的列表（直播中优先，开始时间新到旧）。
  List<LiveStreamSummary> get visibleItems {
    final String needle = _query.toLowerCase();
    final List<LiveStreamSummary> filtered = <LiveStreamSummary>[
      for (final LiveStreamSummary item in _items)
        if (needle.isEmpty ||
            item.title.toLowerCase().contains(needle) ||
            (item.ownerName ?? '').toLowerCase().contains(needle))
          item,
    ];
    filtered.sort(LivePolicy.compareByLiveFirst);
    return filtered;
  }

  void setQuery(String value) {
    final String next = value.trim();
    if (next == _query) return;
    _query = next;
    _notify();
  }

  /// 拉取广场列表；失败记录错误，保留旧列表。
  Future<void> refresh() async {
    if (_loading) return;
    _loading = true;
    _lastError = null;
    _notify();
    try {
      _items = await _api.list();
    } on Object catch (err) {
      _lastError = err is ApiFailure ? err.safeMessage : '刷新失败，请稍后重试';
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// 启动定时自动刷新（8~10 秒一档；默认 9 秒）。
  void startAutoRefresh() {
    _autoTimer?.cancel();
    _autoTimer = _timerFactory(_refreshInterval, () => unawaited(refresh()));
  }

  void stopAutoRefresh() {
    _autoTimer?.cancel();
    _autoTimer = null;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    stopAutoRefresh();
    super.dispose();
  }
}
