import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/config.dart';
import 'package:zfvoice_client/features/chat/message_cache.dart';

StoredMessage _msg(String channel, String id, int at) => StoredMessage(
      channelId: channel,
      msgId: id,
      senderId: 's1',
      senderName: '小明',
      createdAt: at,
      body: 'msg $id',
    );

void main() {
  group('聊天本地缓存 200 条 LRU（任务 31 / AC-17）', () {
    test('超出上限按 createdAt 淘汰最旧条目，保留最新 200 条', () async {
      final InMemoryMessageCache cache =
          InMemoryMessageCache(limit: AppConfig.messageCacheLimitPerChannel);
      const int total = 205;
      for (int i = 0; i < total; i++) {
        await cache.upsert(_msg('c1', 'm$i', i));
      }
      expect(await cache.count('c1'), AppConfig.messageCacheLimitPerChannel);
      final List<StoredMessage> list = await cache.list('c1');
      expect(list.first.createdAt, 5); // 0..4 被淘汰
      expect(list.last.createdAt, total - 1);
    });

    test('不同频道各自独立计数', () async {
      final InMemoryMessageCache cache = InMemoryMessageCache(limit: 5);
      for (int i = 0; i < 7; i++) {
        await cache.upsert(_msg('a', 'a$i', i));
        await cache.upsert(_msg('b', 'b$i', i));
      }
      expect(await cache.count('a'), 5);
      expect(await cache.count('b'), 5);
    });

    test('同一条消息重复写入不重复占位', () async {
      final InMemoryMessageCache cache = InMemoryMessageCache(limit: 5);
      await cache.upsert(_msg('c', 'same', 1));
      await cache.upsert(_msg('c', 'same', 2));
      expect(await cache.count('c'), 1);
    });

    test('返回按时间升序，重启可见（内存实现语义）', () async {
      final InMemoryMessageCache cache = InMemoryMessageCache(limit: 10);
      await cache.upsert(_msg('c', '2', 20));
      await cache.upsert(_msg('c', '1', 10));
      final List<StoredMessage> list = await cache.list('c');
      expect(list.map((StoredMessage m) => m.msgId).toList(), <String>['1', '2']);
    });
  });
}
