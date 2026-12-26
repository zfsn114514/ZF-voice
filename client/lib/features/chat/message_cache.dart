/// 聊天本地缓存（spec 2.7 / FR-08 / AC-17）：每频道严格保留最近 200 条，
/// 超出按 `createdAt` LRU 淘汰；服务端不落历史。
library;

import 'package:flutter/foundation.dart';

import '../../core/config.dart';

enum MessageKind { text, attachment, system }

MessageKind _kindFromJson(Object? raw) => switch (raw) {
      'attachment' => MessageKind.attachment,
      'system' => MessageKind.system,
      _ => MessageKind.text,
    };

@immutable
class StoredMessage {
  const StoredMessage({
    required this.channelId,
    required this.msgId,
    required this.senderId,
    required this.senderName,
    required this.createdAt,
    this.kind = MessageKind.text,
    this.body = '',
    this.fileId,
    this.color = '',
    this.avatarUrl,
    this.fileName,
    this.fileSize,
    this.fileType,
  });

  final String channelId;
  final String msgId;
  final String senderId;
  final String senderName;
  final MessageKind kind;
  final String body;
  final String? fileId;
  final String color;
  final String? avatarUrl;
  final String? fileName;
  final int? fileSize;
  final String? fileType;
  final int createdAt;

  factory StoredMessage.fromJson(Map<String, Object?> json) => StoredMessage(
        channelId: json['channelId'].toString(),
        msgId: json['msgId'].toString(),
        senderId: json['senderId'].toString(),
        senderName: json['senderName'].toString(),
        kind: _kindFromJson(json['kind']),
        body: json['body']?.toString() ?? '',
        fileId: json['fileId']?.toString(),
        color: json['color']?.toString() ?? '',
        avatarUrl: json['avatarUrl']?.toString(),
        fileName: json['fileName']?.toString(),
        fileSize: json['fileSize'] is int ? json['fileSize'] as int : null,
        fileType: json['fileType']?.toString(),
        createdAt: json['createdAt'] is int ? json['createdAt'] as int : 0,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'channelId': channelId,
        'msgId': msgId,
        'senderId': senderId,
        'senderName': senderName,
        'kind': kind.name,
        'body': body,
        'fileId': fileId,
        'color': color,
        'avatarUrl': avatarUrl,
        'fileName': fileName,
        'fileSize': fileSize,
        'fileType': fileType,
        'createdAt': createdAt,
      };
}

abstract interface class MessageCache {
  /// 写入/更新一条消息；超限后自动淘汰最旧条目。
  Future<StoredMessage> upsert(StoredMessage message);

  /// 按时间升序返回某频道缓存。
  Future<List<StoredMessage>> list(String channelId);

  Future<int> count(String channelId);

  /// 清空某频道（退房/切换时可选）。
  Future<void> clear(String channelId);
}

/// 内存实现：测试与默认运行时使用；持久化由上层包装器落盘。
class InMemoryMessageCache implements MessageCache {
  InMemoryMessageCache({this.limit = AppConfig.messageCacheLimitPerChannel});

  final int limit;

  /// channelId → msgId → message
  final Map<String, Map<String, StoredMessage>> _byChannel =
      <String, Map<String, StoredMessage>>{};

  @override
  Future<StoredMessage> upsert(StoredMessage message) async {
    final Map<String, StoredMessage> channel =
        _byChannel.putIfAbsent(message.channelId, () => <String, StoredMessage>{});
    channel[message.msgId] = message;
    _evictIfNeeded(channel);
    return message;
  }

  @override
  Future<List<StoredMessage>> list(String channelId) async {
    final Map<String, StoredMessage>? channel = _byChannel[channelId];
    if (channel == null) return const <StoredMessage>[];
    final List<StoredMessage> list = channel.values.toList()
      ..sort((StoredMessage a, StoredMessage b) => a.createdAt - b.createdAt);
    return list;
  }

  @override
  Future<int> count(String channelId) async =>
      _byChannel[channelId]?.length ?? 0;

  @override
  Future<void> clear(String channelId) async => _byChannel.remove(channelId);

  void _evictIfNeeded(Map<String, StoredMessage> channel) {
    while (channel.length > limit) {
      String? oldestId;
      int? oldestAt;
      for (final MapEntry<String, StoredMessage> entry in channel.entries) {
        final int at = entry.value.createdAt;
        if (oldestAt == null || at < oldestAt) {
          oldestAt = at;
          oldestId = entry.key;
        }
      }
      channel.remove(oldestId);
    }
  }
}
