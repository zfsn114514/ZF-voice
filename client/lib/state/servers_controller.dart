/// 服务器发现、创建与详情控制器（真实调用 `ServersApi`）。
library;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/async_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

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

  /// 当前用户拥有/加入的服务器（离线/隐藏也会返回，与公开发现列表互不干扰）。
  final List<MyServer> _mineItems = <MyServer>[];
  List<MyServer> get mineItems => List<MyServer>.unmodifiable(_mineItems);

  ViewStatus _mineStatus = ViewStatus.idle;
  ViewStatus get mineStatus => _mineStatus;

  AppError? _mineError;
  AppError? get mineError => _mineError;
  String? get mineErrorText => _mineError == null ? null : describeError(_mineError!);

  Server? _detail;

  /// 最近一次成功加载的服务器详情。
  Server? get detail => _detail;

  /// 创建服务器的结果（仅在本次会话内保留，供界面展示一次性注册信息）。
  ServerEnrollmentResult? _lastEnrollment;
  ServerEnrollmentResult? get lastEnrollment => _lastEnrollment;

  Future<void> load() async {
    beginLoading();
    final Future<Result<Page<ServerSummary>>> discoverFuture =
        session.client.servers.discover(limit: pageLimit);
    final Future<Result<Page<MyServer>>> mineFuture = session.client.servers.mine();

    final Result<Page<ServerSummary>> discoverResult = await discoverFuture;
    discoverResult.when(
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

    final Result<Page<MyServer>> mineResult = await mineFuture;
    mineResult.when(
      success: (Page<MyServer> page) {
        _mineItems
          ..clear()
          ..addAll(page.items);
        _applyMineLoaded(isEmpty: _mineItems.isEmpty);
      },
      failure: _applyMineFailure,
    );
  }

  /// 仅刷新「我的服务器」分区；失败不影响公开发现列表状态。
  Future<void> loadMine() async {
    _mineStatus = ViewStatus.loading;
    _mineError = null;
    notifyListeners();
    final Result<Page<MyServer>> result = await session.client.servers.mine();
    result.when(
      success: (Page<MyServer> page) {
        _mineItems
          ..clear()
          ..addAll(page.items);
        _applyMineLoaded(isEmpty: _mineItems.isEmpty);
      },
      failure: _applyMineFailure,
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

  void _applyMineLoaded({required bool isEmpty}) {
    _mineStatus = isEmpty ? ViewStatus.empty : ViewStatus.ready;
    _mineError = null;
    notifyListeners();
  }

  /// 我的服务器分区失败：独立记录错误；会话失效仍全局清退登录，与其它 API 一致。
  void _applyMineFailure(AppError error) {
    _mineError = error;
    if (isSessionExpired(error)) {
      _mineStatus = ViewStatus.unauthorized;
      session.reportUnauthorized();
    } else if (error.code == ContractErrorCodes.rateLimited) {
      _mineStatus = ViewStatus.rateLimited;
    } else {
      _mineStatus = ViewStatus.error;
    }
    notifyListeners();
  }
}
