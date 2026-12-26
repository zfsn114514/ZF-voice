/// 最近访问服务器：去重排序、条数上限、移除与文件往返。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/servers/recent_servers_store.dart';

void main() {
  test('记录去重并按访问时间倒序、最多 8 条', () async {
    final RecentServersController controller = RecentServersController(
      InMemoryRecentServersStore(),
    );
    addTearDown(controller.dispose);

    for (int i = 0; i < 10; i++) {
      await controller.record(serverId: 's$i', name: '服务器 $i');
    }
    expect(controller.items, hasLength(8));
    expect(controller.items.first.name, '服务器 9');
    expect(
      controller.items.map((RecentServer s) => s.serverId),
      isNot(contains('s0')),
    );

    await controller.record(serverId: 's5', name: '改名后的 5');
    expect(controller.items.first.serverId, 's5');
    expect(controller.items.first.name, '改名后的 5');
    expect(
      controller.items.where((RecentServer s) => s.serverId == 's5'),
      hasLength(1),
    );
  });

  test('移除与清空会写回存储', () async {
    final InMemoryRecentServersStore store = InMemoryRecentServersStore();
    final RecentServersController controller = RecentServersController(store);
    addTearDown(controller.dispose);

    await controller.record(serverId: 'a', name: 'A');
    await controller.record(serverId: 'b', name: 'B');
    await controller.remove('a');
    expect(controller.items.single.serverId, 'b');
    expect((await store.load()).single.serverId, 'b');

    await controller.clear();
    expect(controller.items, isEmpty);
    expect(await store.load(), isEmpty);
  });

  test('文件存储可往返，缺失与损坏文件按空列表处理', () async {
    final Directory directory =
        await Directory.systemTemp.createTemp('zfvoice-recent-');
    addTearDown(() => directory.delete(recursive: true));
    final FileRecentServersStore store = FileRecentServersStore(
      directoryProvider: () async => directory,
    );

    expect(await store.load(), isEmpty);

    final RecentServer entry = RecentServer(
      serverId: '019a0000-0000-7000-8000-000000000003',
      name: '主服务器',
      visitedAt: DateTime.utc(2026, 12, 26, 1, 2, 3),
    );
    await store.save(<RecentServer>[entry]);
    final List<RecentServer> loaded = await store.load();
    expect(loaded.single.name, '主服务器');
    expect(loaded.single.visitedAt, DateTime.utc(2026, 12, 26, 1, 2, 3));

    final File file = File(
      '${directory.path}${Platform.pathSeparator}'
      '${FileRecentServersStore.fileName}',
    );
    await file.writeAsString('not json');
    expect(await store.load(), isEmpty);
  });
}