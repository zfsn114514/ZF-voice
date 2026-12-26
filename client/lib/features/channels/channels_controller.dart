/// 频道控制器（FR-06 / AC-10）：
///
/// - 拉取站点频道列表并写入落盘缓存；离线用缓存渲染；
/// - 搜索过滤 + 最近访问排序（最近访问单独持久化，不混服务端数据）；
/// - 创建 / 重命名 / 删除 / 自建后端测试，操作成功后更新本地列表；
/// - 401 回调认证层清会话（本地缓存保留）。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/errors.dart';
import 'channel_models.dart';
import 'channels_api.dart';

enum ChannelsStatus { idle, loading, ok, failed }

class ChannelsController extends ChangeNotifier {
  ChannelsController({
    required ChannelsApi api,
    required ChannelsCache cache,
    required RecentChannelsStore recentStore,
    this.onUnauthorized,
  })  : _api = api,
        _cache = cache,
        _recentStore = recentStore;

  final ChannelsApi _api;
  final ChannelsCache _cache;
  final RecentChannelsStore _recentStore;

  /// 401 回调：认证层清会话并回到内部登录面板。
  final VoidCallback? onUnauthorized;

  List<ChannelSummary> _channels = const <ChannelSummary>[];
  List<RecentChannelEntry> _recent = const <RecentChannelEntry>[];
  String _query = '';
  ChannelsStatus _status = ChannelsStatus.idle;
  AppError? _error;
  String? _token;

  ChannelsStatus get status => _status;
  List<ChannelSummary> get channels => List<ChannelSummary>.unmodifiable(_channels);
  String get query => _query;
  AppError? get error => _error;
  String? get errorText => _error?.safeMessage;
  bool get hasError => _status == ChannelsStatus.failed;
  bool get isLoading => _status == ChannelsStatus.loading;

  /// 当前可见频道：搜索过滤后，最近访问靠前。
  List<ChannelSummary> get visibleChannels {
    final String q = _query.trim().toLowerCase();
    Iterable<ChannelSummary> filtered = _channels;
    if (q.isNotEmpty) {
      filtered = filtered.where(
        (ChannelSummary c) =>
            c.name.toLowerCase().contains(q) || c.descr.toLowerCase().contains(q),
      );
    }
    final List<ChannelSummary> list = filtered.toList();
    if (list.isEmpty) return list;
    final Map<String, ChannelSummary> byId = <String, ChannelSummary>{
      for (final ChannelSummary c in list) c.id: c,
    };
    final List<ChannelSummary> recent = <ChannelSummary>[
      for (final RecentChannelEntry entry in _recent)
        if (byId.containsKey(entry.id)) byId.remove(entry.id)!,
    ];
    final List<ChannelSummary> rest = byId.values.toList()
      ..sort((ChannelSummary a, ChannelSummary b) =>
          a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return <ChannelSummary>[...recent, ...rest];
  }

  /// 启动：先读本地缓存，避免冷启动白屏。
  Future<void> loadCache() async {
    _channels = await _cache.load();
    _recent = await _recentStore.load();
    notifyListeners();
  }

  /// 拉取站点列表；[token] 为空表示匿名读取公开频道。
  Future<void> refresh({String? token}) async {
    _token = token;
    _status = ChannelsStatus.loading;
    _error = null;
    notifyListeners();
    try {
      final List<ChannelSummary> list = await _api.fetchChannels(token: token);
      _channels = list;
      await _cache.saveAll(list);
      _status = ChannelsStatus.ok;
    } on ApiFailure catch (err) {
      if (err.code == 'unauthorized') {
        onUnauthorized?.call();
        _error = err;
        _status = ChannelsStatus.failed;
        notifyListeners();
        return;
      }
      _error = err;
      _status = ChannelsStatus.failed;
    } on Object catch (err) {
      _error = AppError.fromUnknown(err);
      _status = ChannelsStatus.failed;
    }
    notifyListeners();
  }

  void setQuery(String value) {
    if (_query == value) return;
    _query = value;
    notifyListeners();
  }

  /// 记录访问：置顶并去重，按访问时间倒序。
  Future<void> recordVisit(String channelId) async {
    if (channelId.isEmpty) return;
    final List<RecentChannelEntry> next = <RecentChannelEntry>[
      RecentChannelEntry(id: channelId, visitedAt: DateTime.now().toUtc()),
      ..._recent.where((RecentChannelEntry e) => e.id != channelId),
    ].take(20).toList();
    _recent = next;
    notifyListeners();
    await _recentStore.save(_recent);
  }

  Future<ChannelSummary?> createChannel({
    required String? token,
    required String name,
    String descr = '',
    String visibility = 'public',
    String? password,
    String backend = 'cloudflare',
    String? host,
    int? port,
    bool tls = true,
    int? maxUsers,
  }) async {
    final ChannelSummary channel = await _api.createChannel(
      token: token,
      name: name,
      descr: descr,
      visibility: visibility,
      password: password,
      backend: backend,
      host: host,
      port: port,
      tls: tls,
      maxUsers: maxUsers,
    );
    _channels = <ChannelSummary>[channel, ..._channels];
    notifyListeners();
    await _cache.saveAll(_channels);
    return channel;
  }

  Future<ChannelSummary?> renameChannel({
    required String? token,
    required String id,
    String? name,
    String? descr,
    String? visibility,
    String? password,
    int? maxUsers,
  }) async {
    final ChannelSummary updated = await _api.updateChannel(
      token: token,
      id: id,
      name: name,
      descr: descr,
      visibility: visibility,
      password: password,
      maxUsers: maxUsers,
    );
    _channels = <ChannelSummary>[
      for (final ChannelSummary c in _channels)
        c.id == id ? updated : c,
    ];
    notifyListeners();
    await _cache.saveAll(_channels);
    return updated;
  }

  Future<void> removeChannel({required String? token, required String id}) async {
    await _api.deleteChannel(token: token, id: id);
    _channels = <ChannelSummary>[
      for (final ChannelSummary c in _channels)
        if (c.id != id) c,
    ];
    _recent = <RecentChannelEntry>[
      for (final RecentChannelEntry e in _recent)
        if (e.id != id) e,
    ];
    notifyListeners();
    await _cache.saveAll(_channels);
    await _recentStore.save(_recent);
  }

  Future<ServerTestResult> testServer({
    required String? token,
    required String host,
    int? port,
    bool tls = true,
  }) {
    return _api.testServer(token: token, host: host, port: port, tls: tls);
  }

  /// 本地列表中按 ID 取频道（UI 进房 / 重命名菜单用）。
  ChannelSummary? byId(String id) {
    for (final ChannelSummary c in _channels) {
      if (c.id == id) return c;
    }
    return null;
  }

  /// 认证态变化后重新同步（保留本地缓存，不阻塞）。
  Future<void> resync({String? token}) async => refresh(token: token);

  /// 站点返回的当前 Bearer 令牌（供进房控制器取用）。
  String? get token => _token;
}
