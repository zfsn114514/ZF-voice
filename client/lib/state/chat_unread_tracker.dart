/// 聊天未读计数：用户离开列表顶部后到达的新消息只累计提示，不强行滚动。
library;

class ChatUnreadTracker {
  ChatUnreadTracker({this.topThreshold = 80});

  /// 距离顶部多少像素内视为“正在看最新消息”。
  final double topThreshold;

  int _knownCount = 0;
  int _unread = 0;

  int get unread => _unread;

  int get knownCount => _knownCount;

  /// 列表消息数变化时调用。
  ///
  /// 返回是否应该自动滚回顶部：首次加载或用户正在顶部时为 true；
  /// 用户向上翻阅历史时返回 false，并把新增条数累加为未读数。
  bool onMessagesChanged({required int count, required bool atTop}) {
    if (count <= _knownCount) {
      return false;
    }
    final int added = count - _knownCount;
    _knownCount = count;
    if (atTop) {
      _unread = 0;
      return true;
    }
    _unread += added;
    return false;
  }

  /// 用户回到底部（最新消息）时清空未读。
  void markRead() {
    _unread = 0;
  }

  void reset() {
    _knownCount = 0;
    _unread = 0;
  }
}
