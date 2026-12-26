/// 频道模型与本地缓存（spec 2.7 / FR-06 / AC-02 / AC-10）。
///
/// - [ChannelSummary] 与站点 `/api/voice/channels` 公开字段对齐；
/// - [ChannelsCache] 落盘缓存：离线用缓存渲染，不含服务端私有状态；
/// - 最近访问记录单独存于 [RecentChannelsStore]，不与服务端数据混放。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

@immutable
class ChannelSummary {
  const ChannelSummary({
    required this.id,
    required this.name,
    this.descr = '',
    this.onlineCount = 0,
    this.needPassword = false,
    this.visibility = 'public',
    this.backend = 'cloudflare',
    this.serverId,
    this.backendHost,
    this.backendPort,
    this.backendTls = false,
    this.maxUsers = 20,
    this.ownerId,
    this.offline = false,
    this.updatedAt = 0,
  });

  final String id;
  final String name;
  final String descr;
  final int onlineCount;
  final bool needPassword;
  final String visibility;

  /// `cloudflare` | `self_hosted`（与站点 `backend` 字段对齐）。
  final String backend;
  final String? serverId;
  final String? backendHost;
  final int? backendPort;
  final bool backendTls;
  final int maxUsers;
  final String? ownerId;
  final bool offline;
  final int updatedAt;

  bool get isPublic => visibility == 'public';
  bool get isSelfHosted => backend == 'self_hosted' || backend == 'self';

  factory ChannelSummary.fromJson(Map<String, Object?> json) => ChannelSummary(
        id: json['id']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        descr: json['descr']?.toString() ?? '',
        onlineCount: json['online'] is int ? json['online'] as int : 0,
        needPassword: json['hasPassword'] == true ||
            json['needPassword'] == true ||
            json['private'] == true ||
            json['visibility'] == 'private',
        visibility: json['visibility']?.toString() ?? 'public',
        backend: json['backend']?.toString() ?? 'cloudflare',
        serverId: json['serverId']?.toString(),
        backendHost: json['backendHost']?.toString(),
        backendPort: json['backendPort'] is int ? json['backendPort'] as int : null,
        backendTls: json['backendTls'] == true,
        maxUsers: json['maxUsers'] is int ? json['maxUsers'] as int : 20,
        ownerId: json['ownerId']?.toString(),
        offline: json['offline'] == true,
        updatedAt: json['updatedAt'] is int ? json['updatedAt'] as int : 0,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'descr': descr,
        'online': onlineCount,
        'needPassword': needPassword,
        'visibility': visibility,
        'backend': backend,
        'serverId': serverId,
        'backendHost': backendHost,
        'backendPort': backendPort,
        'backendTls': backendTls,
        'maxUsers': maxUsers,
        'ownerId': ownerId,
        'offline': offline,
        'updatedAt': updatedAt,
      };

  ChannelSummary copyWith({
    String? name,
    String? descr,
    String? visibility,
    bool? needPassword,
  }) {
    return ChannelSummary(
      id: id,
      name: name ?? this.name,
      descr: descr ?? this.descr,
      onlineCount: onlineCount,
      needPassword: needPassword ?? this.needPassword,
      visibility: visibility ?? this.visibility,
      backend: backend,
      serverId: serverId,
      backendHost: backendHost,
      backendPort: backendPort,
      backendTls: backendTls,
      maxUsers: maxUsers,
      ownerId: ownerId,
      offline: offline,
      updatedAt: updatedAt,
    );
  }
}

abstract interface class ChannelsCache {
  Future<List<ChannelSummary>> load();
  Future<void> saveAll(List<ChannelSummary> channels);
  Future<void> clear();
}

/// 内存实现；持久化包装器在外壳启动/刷新时落盘，支撑未登录灰态。
class InMemoryChannelsCache implements ChannelsCache {
  List<ChannelSummary> _channels = const <ChannelSummary>[];

  @override
  Future<List<ChannelSummary>> load() async => _channels;

  @override
  Future<void> saveAll(List<ChannelSummary> channels) async => _channels = channels;

  @override
  Future<void> clear() async => _channels = const <ChannelSummary>[];
}

/// 落盘频道缓存：写入应用支持目录下的 `channels_cache.json`。
///
/// 任何 IO / 解析错误都按空缓存处理：缓存损坏不应阻塞主界面渲染。
class FileChannelsCache implements ChannelsCache {
  FileChannelsCache({Future<Directory> Function()? directoryProvider})
      : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  static const String fileName = 'channels_cache.json';

  Future<File> _file() async {
    final Directory directory = await _directoryProvider();
    return File('${directory.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<List<ChannelSummary>> load() async {
    try {
      final File file = await _file();
      if (!await file.exists()) return const <ChannelSummary>[];
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) return const <ChannelSummary>[];
      return decoded
          .whereType<Map<Object?, Object?>>()
          .map((Object? e) => ChannelSummary.fromJson(
              Map<String, Object?>.from(e as Map<Object?, Object?>)))
          .toList();
    } catch (_) {
      return const <ChannelSummary>[];
    }
  }

  @override
  Future<void> saveAll(List<ChannelSummary> channels) async {
    try {
      final File file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode(<Object?>[for (final ChannelSummary c in channels) c.toJson()]),
        flush: true,
      );
    } catch (_) {
      // 缓存落盘是尽力而为，失败不影响当前会话渲染。
    }
  }

  @override
  Future<void> clear() async {
    try {
      final File file = await _file();
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 忽略删除失败。
    }
  }
}

/// 一条最近访问记录（只存频道 ID 与访问时间，名称由当前频道列表解析）。
class RecentChannelEntry {
  const RecentChannelEntry({required this.id, required this.visitedAt});

  final String id;
  final DateTime visitedAt;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'visitedAt': visitedAt.toUtc().toIso8601String(),
      };

  factory RecentChannelEntry.fromJson(Map<String, Object?> json) =>
      RecentChannelEntry(
        id: json['id']!.toString(),
        visitedAt: DateTime.parse(json['visitedAt']!.toString()).toUtc(),
      );
}

/// 最近访问记录存储抽象；测试注入内存实现。
abstract class RecentChannelsStore {
  Future<List<RecentChannelEntry>> load();
  Future<void> save(List<RecentChannelEntry> entries);
}

/// 落盘最近访问：`recent_channels.json`。
class FileRecentChannelsStore implements RecentChannelsStore {
  FileRecentChannelsStore({Future<Directory> Function()? directoryProvider})
      : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  static const String fileName = 'recent_channels.json';

  Future<File> _file() async {
    final Directory directory = await _directoryProvider();
    return File('${directory.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<List<RecentChannelEntry>> load() async {
    try {
      final File file = await _file();
      if (!await file.exists()) return const <RecentChannelEntry>[];
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! List) return const <RecentChannelEntry>[];
      return decoded
          .whereType<Map<Object?, Object?>>()
          .map((Object? e) =>
              RecentChannelEntry.fromJson(Map<String, Object?>.from(e as Map<Object?, Object?>)))
          .toList();
    } catch (_) {
      return const <RecentChannelEntry>[];
    }
  }

  @override
  Future<void> save(List<RecentChannelEntry> entries) async {
    try {
      final File file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode(<Object?>[for (final RecentChannelEntry e in entries) e.toJson()]),
        flush: true,
      );
    } catch (_) {
      // 本地记录尽力而为，失败不影响浏览频道。
    }
  }
}

/// 内存最近访问实现，供测试与未配置持久化时使用。
class InMemoryRecentChannelsStore implements RecentChannelsStore {
  InMemoryRecentChannelsStore([List<RecentChannelEntry> initial = const <RecentChannelEntry>[]])
      : _items = List<RecentChannelEntry>.of(initial);

  List<RecentChannelEntry> _items;

  @override
  Future<List<RecentChannelEntry>> load() async => List<RecentChannelEntry>.of(_items);

  @override
  Future<void> save(List<RecentChannelEntry> entries) async =>
      _items = List<RecentChannelEntry>.of(entries);
}
