/// 最近访问服务器本地记录（只保存服务器 ID、名称与访问时间，不含令牌）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// 一条最近访问记录。
class RecentServer {
  const RecentServer({
    required this.serverId,
    required this.name,
    required this.visitedAt,
  });

  final String serverId;
  final String name;
  final DateTime visitedAt;

  factory RecentServer.fromJson(Map<String, Object?> json) {
    return RecentServer(
      serverId: json['serverId']! as String,
      name: json['name']! as String,
      visitedAt: DateTime.parse(json['visitedAt']! as String).toUtc(),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'serverId': serverId,
        'name': name,
        'visitedAt': visitedAt.toUtc().toIso8601String(),
      };
}

/// 最近访问记录存储抽象；测试注入内存实现。
abstract class RecentServersStore {
  Future<List<RecentServer>> load();

  Future<void> save(List<RecentServer> servers);
}

/// 写入应用支持目录下的 `recent_servers.json`；错误按空列表处理。
class FileRecentServersStore implements RecentServersStore {
  FileRecentServersStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider =
            directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  static const String fileName = 'recent_servers.json';

  Future<File> _file() async {
    final Directory directory = await _directoryProvider();
    return File('${directory.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<List<RecentServer>> load() async {
    try {
      final File file = await _file();
      if (!await file.exists()) {
        return <RecentServer>[];
      }
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) {
        return <RecentServer>[];
      }
      return <RecentServer>[
        for (final Object? item in decoded)
          if (item is Map)
            RecentServer.fromJson(item.cast<String, Object?>()),
      ];
    } catch (_) {
      return <RecentServer>[];
    }
  }

  @override
  Future<void> save(List<RecentServer> servers) async {
    try {
      final File file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode(<Object?>[for (final RecentServer s in servers) s.toJson()]),
        flush: true,
      );
    } catch (_) {
      // 本地记录是尽力而为，失败不影响浏览服务器。
    }
  }
}

/// 内存实现，供测试与未配置持久化时使用。
class InMemoryRecentServersStore implements RecentServersStore {
  InMemoryRecentServersStore([List<RecentServer> initial = const <RecentServer>[]])
      : _items = List<RecentServer>.of(initial);

  List<RecentServer> _items;

  @override
  Future<List<RecentServer>> load() async => List<RecentServer>.of(_items);

  @override
  Future<void> save(List<RecentServer> servers) async {
    _items = List<RecentServer>.of(servers);
  }
}

/// 最近访问列表：去重、按访问时间倒序、限制条数。
class RecentServersController extends ChangeNotifier {
  RecentServersController(this._store, {this.maxEntries = 8});

  final RecentServersStore _store;
  final int maxEntries;

  List<RecentServer> _items = const <RecentServer>[];
  List<RecentServer> get items => List<RecentServer>.unmodifiable(_items);

  Future<void> load() async {
    _items = _sorted(await _store.load());
    notifyListeners();
  }

  Future<void> record({required String serverId, required String name}) async {
    final List<RecentServer> next = _sorted(<RecentServer>[
      RecentServer(
        serverId: serverId,
        name: name,
        visitedAt: DateTime.now().toUtc(),
      ),
      ..._items.where((RecentServer s) => s.serverId != serverId),
    ]);
    _items = next;
    notifyListeners();
    await _store.save(_items);
  }

  Future<void> remove(String serverId) async {
    if (!_items.any((RecentServer s) => s.serverId == serverId)) {
      return;
    }
    _items = <RecentServer>[
      for (final RecentServer s in _items)
        if (s.serverId != serverId) s,
    ];
    notifyListeners();
    await _store.save(_items);
  }

  Future<void> clear() async {
    if (_items.isEmpty) {
      return;
    }
    _items = const <RecentServer>[];
    notifyListeners();
    await _store.save(_items);
  }

  List<RecentServer> _sorted(List<RecentServer> input) {
    final List<RecentServer> list = List<RecentServer>.of(input)
      ..sort((RecentServer a, RecentServer b) =>
          b.visitedAt.compareTo(a.visitedAt));
    return list.take(maxEntries).toList(growable: false);
  }
}