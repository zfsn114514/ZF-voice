/// 频道模型与本地缓存（spec 2.7 / FR-06 / AC-02 / AC-10）。
library;

import 'package:flutter/foundation.dart';

@immutable
class ChannelSummary {
  const ChannelSummary({
    required this.id,
    required this.name,
    this.onlineCount = 0,
    this.needPassword = false,
    this.visibility = 'public',
    this.backendHost,
    this.backendPort,
    this.backendTls = false,
    this.updatedAt = 0,
  });

  final String id;
  final String name;
  final int onlineCount;
  final bool needPassword;
  final String visibility;
  final String? backendHost;
  final int? backendPort;
  final bool backendTls;
  final int updatedAt;

  bool get isPublic => visibility == 'public';

  factory ChannelSummary.fromJson(Map<String, Object?> json) => ChannelSummary(
        id: json['id']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        onlineCount: json['online'] is int ? json['online'] as int : 0,
        needPassword: json['needPassword'] == true || json['visibility'] == 'private',
        visibility: json['visibility']?.toString() ?? 'public',
        backendHost: json['backendHost']?.toString(),
        backendPort: json['backendPort'] is int ? json['backendPort'] as int : null,
        backendTls: json['backendTls'] == true,
        updatedAt: json['updatedAt'] is int ? json['updatedAt'] as int : 0,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'online': onlineCount,
        'needPassword': needPassword,
        'visibility': visibility,
        'backendHost': backendHost,
        'backendPort': backendPort,
        'backendTls': backendTls,
        'updatedAt': updatedAt,
      };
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
