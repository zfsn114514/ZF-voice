import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/chat/file_message_cache.dart';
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
  group('文件消息缓存：200 条 LRU 落盘（FR-08 / AC-17）', () {
    test('超出上限淘汰最旧条目，重启后从磁盘可见', () async {
      final Directory dir = await Directory.systemTemp.createTemp('zfvoice-cache-test');
      addTearDown(() => dir.delete(recursive: true));

      FileMessageCache build() => FileMessageCache(
            directoryProvider: () async => dir,
          );

      final FileMessageCache cache = build();
      const int total = 205;
      for (int i = 0; i < total; i++) {
        await cache.upsert(_msg('c1', 'm$i', i));
      }
      expect(await cache.count('c1'), 200);
      final List<StoredMessage> list = await cache.list('c1');
      expect(list.first.createdAt, 5); // 0..4 被淘汰
      expect(list.last.createdAt, total - 1);

      // 模拟重启：新建实例从同一文件恢复。
      final FileMessageCache restarted = build();
      final List<StoredMessage> restored = await restarted.list('c1');
      expect(restored.length, 200);
      expect(restored.first.createdAt, 5);
      expect(restored.last.createdAt, total - 1);
    });

    test('不同频道各自独立计数并分别落盘', () async {
      final Directory dir = await Directory.systemTemp.createTemp('zfvoice-cache-test2');
      addTearDown(() => dir.delete(recursive: true));
      final FileMessageCache cache =
          FileMessageCache(directoryProvider: () async => dir);
      for (int i = 0; i < 205; i++) {
        await cache.upsert(_msg('a', 'a$i', i));
        await cache.upsert(_msg('b', 'b$i', i));
      }
      expect(await cache.count('a'), 200);
      expect(await cache.count('b'), 200);
    });

    test('损坏文件按空缓存处理，不抛异常', () async {
      final Directory dir = await Directory.systemTemp.createTemp('zfvoice-cache-test3');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}\\messages_cache.json').writeAsString('{broken');
      final FileMessageCache cache =
          FileMessageCache(directoryProvider: () async => dir);
      expect(await cache.list('x'), isEmpty);
      await cache.upsert(_msg('x', '1', 1));
      expect(await cache.count('x'), 1);
    });
  });
}
