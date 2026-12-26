/// 服务器发现、创建与详情控制器（真实调用 `ServersApi`）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/async_controller.dart';

class ServersController extends AsyncController {
  ServersController(super.session);

  static const int pageLimit = 20;

  final List<ServerSummary> _items = <ServerSummary>[];
  List<ServerSummary> get items => List<ServerSummary>.unmodifiable(_items);

  String? _nextCursor;
  bool _hasMore = false;
  bool _loadingMore = false;

  bool get hasMore => _hasMore;
  bool get loadingMore => _loadingMore;

  String _query = '';

  /// 当前搜索词（已去首尾空白）；只过滤已加载的服务器，不额外请求。
  String get query => _query;

  /// 更新搜索词；相同值不触发通知。
  void setQuery(String value) {
    final String next = value.trim();
    if (next == _query) {
      return;
    }
    _query = next;
    notifyListeners();
  }

  /// 按名称或区域过滤后的服务器列表。
  List<ServerSummary> get visibleItems {
    if (_query.isEmpty) {
      return items;
    }
    final String needle = _query.toLowerCase();
    return <ServerSummary>[
      for (final ServerSummary server in _items)
        if (server.name.toLowerCase().contains(needle) ||
            (server.region?.toLowerCase().contains(needle) ?? false))
          server,
    ];
  }

  Server? _detail;

  /// 最近一次成功加载的服务器详情。
  Server? get detail => _detail;

  /// 创建服务器的结果（仅在本次会话内保留，供界面展示一次性注册信息）。
  ServerEnrollmentResult? _lastEnrollment;
  ServerEnrollmentResult? get lastEnrollment => _lastEnrollment;

  Future<void> load() async {
    beginLoading();
    final Result<Page<ServerSummary>> result =
        await session.client.servers.discover(limit: pageLimit);
    result.when(
      success: (Page<ServerSummary> page) {
        _items
          ..clear()
          ..addAll(page.items);
        _nextCursor = page.nextCursor;
        _hasMore = page.hasMore;
        applyLoaded(isEmpty: _items.isEmpty);
      },
      failure: applyFailure,
    );
  }

  Future<void> loadMore() async {
    final String? cursor = _nextCursor;
    if (cursor == null || _loadingMore || status.isBusy) {
      return;
    }
    _loadingMore = true;
    notifyListeners();
    final Result<Page<ServerSummary>> result =
        await session.client.servers.discover(cursor: cursor, limit: pageLimit);
    _loadingMore = false;
    result.when(
      success: (Page<ServerSummary> page) {
        _items.addAll(page.items);
        _nextCursor = page.nextCursor;
        _hasMore = page.hasMore;
        applyLoaded(isEmpty: _items.isEmpty);
      },
      failure: applyFailure,
    );
  }

  /// 加载服务器详情；成功返回详情，失败返回 null（错误已写入状态）。
  Future<Server?> loadDetail(String serverId) async {
    beginLoading();
    final Result<Server> result = await session.client.servers.get(serverId);
    Server? server;
    result.when(
      success: (Server value) {
        server = value;
        _detail = value;
        applyLoaded(isEmpty: false);
      },
      failure: applyFailure,
    );
    return server;
  }

  /// 创建服务器；成功返回注册结果（含一次性主机注册令牌），失败返回 null。
  Future<ServerEnrollmentResult?> create({
    required String name,
    String? description,
    String? region,
  }) async {
    beginAction();
    final Result<ServerEnrollmentResult> result = await session.client.servers.create(
      CreateServerRequest(
        name: name,
        description: description == null || description.isEmpty ? null : description,
        region: region == null || region.isEmpty ? null : region,
      ),
    );
    ServerEnrollmentResult? enrollment;
    result.when(
      success: (ServerEnrollmentResult value) {
        enrollment = value;
        _lastEnrollment = value;
        _detail = value.server;
        endAction();
      },
      failure: applyActionFailure,
    );
    return enrollment;
  }
}
