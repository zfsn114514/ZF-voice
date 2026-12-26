/// 直播目录与开播申请控制器（真实调用 `LivestreamsApi`）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/async_controller.dart';

class LivestreamsController extends AsyncController {
  LivestreamsController(super.session);

  static const int pageLimit = 20;

  final List<Livestream> _items = <Livestream>[];
  List<Livestream> get items => List<Livestream>.unmodifiable(_items);

  String? _nextCursor;
  bool _hasMore = false;
  bool _loadingMore = false;
  bool get hasMore => _hasMore;
  bool get loadingMore => _loadingMore;

  String _query = '';

  /// 当前搜索词（已去首尾空白）。
  String get query => _query;

  /// 更新搜索词；只过滤已加载直播。
  void setQuery(String value) {
    final String next = value.trim();
    if (next == _query) {
      return;
    }
    _query = next;
    notifyListeners();
  }

  /// 按标题或服务器名过滤后的直播列表。
  List<Livestream> get visibleItems {
    if (_query.isEmpty) {
      return items;
    }
    final String needle = _query.toLowerCase();
    return <Livestream>[
      for (final Livestream livestream in _items)
        if (livestream.title.toLowerCase().contains(needle) ||
            livestream.serverName.toLowerCase().contains(needle))
          livestream,
    ];
  }

  Livestream? _detail;
  Livestream? get detail => _detail;

  Future<void> load() async {
    beginLoading();
    final Result<Page<Livestream>> result =
        await session.client.livestreams.discover(limit: pageLimit);
    result.when(
      success: (Page<Livestream> page) {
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
    final Result<Page<Livestream>> result = await session.client.livestreams.discover(
      cursor: cursor,
      limit: pageLimit,
    );
    _loadingMore = false;
    result.when(
      success: (Page<Livestream> page) {
        _items.addAll(page.items);
        _nextCursor = page.nextCursor;
        _hasMore = page.hasMore;
        applyLoaded(isEmpty: _items.isEmpty);
      },
      failure: applyFailure,
    );
  }

  Future<Livestream?> loadDetail(String livestreamId) async {
    beginLoading();
    final Result<Livestream> result =
        await session.client.livestreams.get(livestreamId);
    Livestream? livestream;
    result.when(
      success: (Livestream value) {
        livestream = value;
        _detail = value;
        applyLoaded(isEmpty: false);
      },
      failure: applyFailure,
    );
    return livestream;
  }

  /// 提交开播申请（需登录）；成功返回申请记录。
  Future<LivestreamRequest?> request({
    required String serverId,
    required String channelId,
    required String title,
  }) async {
    beginAction();
    final Result<LivestreamRequest> result = await session.client.livestreams.request(
      serverId,
      CreateLivestreamRequestRequest(channelId: channelId, title: title),
    );
    LivestreamRequest? created;
    result.when(
      success: (LivestreamRequest value) {
        created = value;
        endAction();
      },
      failure: applyActionFailure,
    );
    return created;
  }

  /// 结束直播（服务端校验主播/管理员权限）。
  Future<bool> endLivestream(String livestreamId) async {
    beginAction();
    final Result<void> result =
        await session.client.livestreams.end(livestreamId);
    bool ok = false;
    result.when(
      success: (void _) {
        ok = true;
        _detail = null;
        endAction();
      },
      failure: applyActionFailure,
    );
    return ok;
  }
}
