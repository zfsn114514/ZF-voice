/// 未读计数：顶部自动滚动、翻阅历史累计与回底部清零。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/state/chat_unread_tracker.dart';

void main() {
  test('首次加载在顶部时自动滚动且无未读', () {
    final ChatUnreadTracker tracker = ChatUnreadTracker();

    expect(tracker.onMessagesChanged(count: 20, atTop: true), isTrue);
    expect(tracker.unread, 0);
    expect(tracker.knownCount, 20);
  });

  test('翻阅历史时新消息累计为未读且不自动滚动', () {
    final ChatUnreadTracker tracker = ChatUnreadTracker();
    tracker.onMessagesChanged(count: 20, atTop: true);

    expect(tracker.onMessagesChanged(count: 22, atTop: false), isFalse);
    expect(tracker.unread, 2);

    expect(tracker.onMessagesChanged(count: 23, atTop: false), isFalse);
    expect(tracker.unread, 3);
  });

  test('回到底部时清空未读并恢复自动滚动', () {
    final ChatUnreadTracker tracker = ChatUnreadTracker();
    tracker.onMessagesChanged(count: 20, atTop: true);
    tracker.onMessagesChanged(count: 22, atTop: false);

    expect(tracker.onMessagesChanged(count: 23, atTop: true), isTrue);
    expect(tracker.unread, 0);
  });

  test('消息数减少或不变不产生未读', () {
    final ChatUnreadTracker tracker = ChatUnreadTracker();
    tracker.onMessagesChanged(count: 10, atTop: true);
    tracker.onMessagesChanged(count: 12, atTop: false);

    expect(tracker.onMessagesChanged(count: 12, atTop: false), isFalse);
    expect(tracker.onMessagesChanged(count: 9, atTop: false), isFalse);
    expect(tracker.unread, 2);
  });

  test('markRead 与 reset 清理状态', () {
    final ChatUnreadTracker tracker = ChatUnreadTracker();
    tracker.onMessagesChanged(count: 5, atTop: true);
    tracker.onMessagesChanged(count: 8, atTop: false);
    expect(tracker.unread, 3);

    tracker.markRead();
    expect(tracker.unread, 0);

    tracker.reset();
    expect(tracker.knownCount, 0);
    expect(tracker.unread, 0);
  });
}