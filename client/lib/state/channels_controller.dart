/// 频道列表、创建、加入与成员控制器（真实调用 `ChannelsApi`）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/async_controller.dart';

class ChannelsController extends AsyncController {
  ChannelsController(super.session);

  static const int pageLimit = 20;

  final List<Channel> _items = <Channel>[];
  List<Channel> get items => List<Channel>.unmodifiable(_items);

  String? _nextCursor;
  bool _hasMore = false;
  bool _loadingMore = false;
  bool get hasMore => _hasMore;
  bool get loadingMore => _loadingMore;

  String _query = '';

  /// 当前搜索词（已去首尾空白）。
  String get query => _query;

  /// 更新搜索词；只过滤已加载频道。
  void setQuery(String value) {
    final String next = value.trim();
    if (next == _query) {
      return;
    }
    _query = next;
    notifyListeners();
  }

  /// 按名称或主题过滤后的频道列表。
  List<Channel> get visibleItems {
    if (_query.isEmpty) {
      return items;
    }
    final String needle = _query.toLowerCase();
    return <Channel>[
      for (final Channel channel in _items)
        if (channel.name.toLowerCase().contains(needle) ||
            (channel.topic?.toLowerCase().contains(needle) ?? false))
          channel,
    ];
  }

  final List<Member> _members = <Member>[];
  List<Member> get members => List<Member>.unmodifiable(_members);

  ChannelJoinResult? _lastJoin;

  /// 最近一次成功加入频道的结果。
  ChannelJoinResult? get lastJoin => _lastJoin;

  Future<void> load(String serverId) async {
    beginLoading();
    final Result<Page<Channel>> result =
        await session.client.channels.list(serverId, limit: pageLimit);
    result.when(
      success: (Page<Channel> page) {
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

  Future<void> loadMore(String serverId) async {
    final String? cursor = _nextCursor;
    if (cursor == null || _loadingMore || status.isBusy) {
      return;
    }
    _loadingMore = true;
    notifyListeners();
    final Result<Page<Channel>> result = await session.client.channels.list(
      serverId,
      cursor: cursor,
      limit: pageLimit,
    );
    _loadingMore = false;
    result.when(
      success: (Page<Channel> page) {
        _items.addAll(page.items);
        _nextCursor = page.nextCursor;
        _hasMore = page.hasMore;
        applyLoaded(isEmpty: _items.isEmpty);
      },
      failure: applyFailure,
    );
  }

  /// 创建频道；成功返回频道，失败返回 null。
  Future<Channel?> create({
    required String serverId,
    required String name,
    String? topic,
    required ChannelVisibility visibility,
    String? password,
    bool? whitelistEnabled,
    int? maxMembers,
  }) async {
    beginAction();
    final Result<Channel> result = await session.client.channels.create(
      serverId,
      ChannelWriteRequest(
        name: name,
        topic: topic == null || topic.isEmpty ? null : topic,
        visibility: visibility,
        password: password == null || password.isEmpty
            ? null
            : Present<String?>(password),
        whitelistEnabled: whitelistEnabled,
        maxMembers: maxMembers == null ? null : Present<int?>(maxMembers),
      ),
    );
    Channel? channel;
    result.when(
      success: (Channel value) {
        channel = value;
        _items.add(value);
        endAction();
      },
      failure: applyActionFailure,
    );
    return channel;
  }

  /// 用更新后的频道替换列表中的同 ID 项；不存在时忽略。
  void replace(Channel channel) {
    final int index = _items.indexWhere(
      (Channel item) => item.channelId == channel.channelId,
    );
    if (index < 0) {
      return;
    }
    _items[index] = channel;
    notifyListeners();
  }

  /// 从本地列表移除频道（删除成功后调用，或用于外部已删除的同步）。
  void removeChannel(String channelId) {
    final int before = _items.length;
    _items.removeWhere((Channel item) => item.channelId == channelId);
    if (_items.length != before) {
      notifyListeners();
    }
  }

  /// 删除频道；成功后从列表移除并返回 true，失败返回 false。
  Future<bool> deleteChannel(String channelId) async {
    beginAction();
    final Result<void> result = await session.client.channels.delete(channelId);
    bool deleted = false;
    result.when(
      success: (_) {
        deleted = true;
        removeChannel(channelId);
        endAction();
      },
      failure: applyActionFailure,
    );
    return deleted;
  }

  /// 加入频道（密码/白名单/封禁/容量由服务端校验）；成功返回加入结果。
  Future<ChannelJoinResult?> join({
    required String channelId,
    String? password,
  }) async {
    beginAction();
    final Result<ChannelJoinResult> result = await session.client.channels.join(
      channelId,
      request: JoinChannelRequest(
        channelPassword: password == null || password.isEmpty ? null : password,
      ),
    );
    ChannelJoinResult? joined;
    result.when(
      success: (ChannelJoinResult value) {
        joined = value;
        _lastJoin = value;
        endAction();
      },
      failure: applyActionFailure,
    );
    return joined;
  }

  Future<void> loadMembers(String channelId) async {
    final Result<Page<Member>> result =
        await session.client.channels.listMembers(channelId, limit: pageLimit);
    result.when(
      success: (Page<Member> page) {
        _members
          ..clear()
          ..addAll(page.items);
        applyLoaded(isEmpty: _members.isEmpty);
      },
      failure: applyFailure,
    );
  }
}
