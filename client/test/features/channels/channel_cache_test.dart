/// 频道落盘缓存与最近访问存储读写测试（FR-06 / AC-10）。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/channels/channel_models.dart';

void main() {
  group('FileChannelsCache', () {
    late Directory tempDir;
    late FileChannelsCache cache;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('zf-chan-cache');
      cache = FileChannelsCache(directoryProvider: () async => tempDir);
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('空缓存读取为空', () async {
      expect(await cache.load(), isEmpty);
    });

    test('写入后可读回，字段不丢', () async {
      const List<ChannelSummary> channels = <ChannelSummary>[
        ChannelSummary(
          id: 'ch-1',
          name: '综合频道',
          onlineCount: 3,
          needPassword: true,
          visibility: 'private',
          backend: 'self_hosted',
          serverId: 'srv-1',
          maxUsers: 20,
        ),
        ChannelSummary(id: 'ch-2', name: '云频道', onlineCount: 0),
      ];
      await cache.saveAll(channels);

      final List<ChannelSummary> loaded = await cache.load();
      expect(loaded.length, 2);
      expect(loaded[0].id, 'ch-1');
      expect(loaded[0].name, '综合频道');
      expect(loaded[0].needPassword, isTrue);
      expect(loaded[0].visibility, 'private');
      expect(loaded[0].backend, 'self_hosted');
      expect(loaded[0].serverId, 'srv-1');
      expect(loaded[0].onlineCount, 3);
      expect(loaded[1].id, 'ch-2');
    });

    test('清空后读取为空', () async {
      await cache.saveAll(const <ChannelSummary>[
        ChannelSummary(id: 'ch-1', name: '临时'),
      ]);
      await cache.clear();
      expect(await cache.load(), isEmpty);
    });

    test('损坏文件按空缓存处理', () async {
      final File file = File('${tempDir.path}${Platform.pathSeparator}${FileChannelsCache.fileName}');
      await file.writeAsString('{not-json');
      expect(await cache.load(), isEmpty);
    });
  });

  group('FileRecentChannelsStore', () {
    late Directory tempDir;
    late FileRecentChannelsStore store;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('zf-recent');
      store = FileRecentChannelsStore(directoryProvider: () async => tempDir);
    });

    tearDown(() async {
      if (await tempDir.exists()) await tempDir.delete(recursive: true);
    });

    test('记录读写往返', () async {
      await store.save(<RecentChannelEntry>[
        RecentChannelEntry(id: 'ch-1', visitedAt: _dt(2)),
        RecentChannelEntry(id: 'ch-2', visitedAt: _dt(1)),
      ]);
      final List<RecentChannelEntry> loaded = await store.load();
      expect(loaded.map((RecentChannelEntry e) => e.id), <String>['ch-1', 'ch-2']);
      expect(loaded[0].visitedAt, _dt(2));
    });

    test('损坏文件按空列表处理', () async {
      final File file = File('${tempDir.path}${Platform.pathSeparator}${FileRecentChannelsStore.fileName}');
      await file.writeAsString('???');
      expect(await store.load(), isEmpty);
    });
  });
}

DateTime _dt(int minutes) =>
    DateTime.utc(2026, 1, 1, 0, minutes);
