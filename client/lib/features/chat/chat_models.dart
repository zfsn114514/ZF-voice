/// 聊天消息与附件模型（对齐站点房间 WebSocket 协议，voice-room.js / voice.js）。
///
/// 消息协议字段（入站 `chat`）：
/// `{ t:"chat", id, memberId, name, color, avatarUrl, text, file, ts }`；
/// 附件 `file: { id, name, size, type, url }`，URL 永远由附件 ID 拼出。
library;

import 'package:flutter/foundation.dart';

/// 聊天附件元数据（站点 `/api/voice/files` 上传响应形状）。
@immutable
class ChatAttachment {
  const ChatAttachment({
    required this.id,
    required this.name,
    required this.size,
    required this.type,
    this.url,
  });

  final String id;
  final String name;
  final int size;
  final String type;

  /// 站点下载路径（`/api/voice/files/<id>`）；为空时由 [id] 拼接。
  final String? url;

  /// 完整下载地址路径（相对站点基址）。
  String get downloadPath => url ?? '/api/voice/files/$id';

  factory ChatAttachment.fromWs(Map<String, Object?> json) {
    final Object? rawUrl = json['url'];
    return ChatAttachment(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? '附件',
      size: json['size'] is int ? json['size'] as int : 0,
      type: json['type']?.toString() ?? 'application/octet-stream',
      url: rawUrl is String && rawUrl.isNotEmpty ? rawUrl : null,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'size': size,
        'type': type,
        'url': url,
      };
}

/// 一条房间聊天消息。
@immutable
class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.ts,
    this.color = '',
    this.avatarUrl,
    this.text = '',
    this.attachment,
    this.isSelf = false,
  });

  final String id;
  final String senderId;
  final String senderName;
  final String color;
  final String? avatarUrl;
  final String text;
  final ChatAttachment? attachment;

  /// 是否为本地账号发出（由控制器按 selfId 标注）。
  final bool isSelf;

  /// Unix 毫秒时间戳（以服务端 `ts` 为准）。
  final int ts;

  bool get hasAttachment => attachment != null;

  factory ChatMessage.fromWs(Map<String, Object?> json, String selfId) {
    final Object? file = json['file'];
    return ChatMessage(
      id: json['id']?.toString() ?? '',
      senderId: json['memberId']?.toString() ?? json['senderId']?.toString() ?? '',
      senderName: json['name']?.toString() ?? '成员',
      color: json['color']?.toString() ?? '',
      avatarUrl: json['avatarUrl']?.toString(),
      text: json['text']?.toString() ?? '',
      attachment: file is Map<String, Object?> ? ChatAttachment.fromWs(file) : null,
      ts: json['ts'] is int ? json['ts'] as int : 0,
      isSelf: (json['memberId']?.toString() ?? '') == selfId,
    );
  }

  ChatMessage copyWith({bool? isSelf}) => ChatMessage(
        id: id,
        senderId: senderId,
        senderName: senderName,
        color: color,
        avatarUrl: avatarUrl,
        text: text,
        attachment: attachment,
        ts: ts,
        isSelf: isSelf ?? this.isSelf,
      );
}

/// 房间成员（DO `members` 事件形状）。
@immutable
class RoomMember {
  const RoomMember({
    required this.id,
    required this.name,
    required this.role,
    this.color = '',
    this.avatarUrl,
    this.mic = true,
    this.deaf = false,
    this.speaking = false,
    this.sharing = false,
  });

  final String id;
  final String name;

  /// `admin` | `user` | `guest`（站点 DO 附件 `role`）。
  final String role;
  final String color;
  final String? avatarUrl;
  final bool mic;
  final bool deaf;
  final bool speaking;
  final bool sharing;

  bool get isAdmin => role == 'admin';
  bool get isGuest => role == 'guest';

  /// 角色展示文案。
  String get roleLabel => switch (role) {
        'admin' => '管理员',
        'guest' => '游客',
        _ => '成员',
      };

  factory RoomMember.fromWs(Map<String, Object?> json) => RoomMember(
        id: json['id']?.toString() ?? '',
        name: json['name']?.toString() ?? '成员',
        role: json['role']?.toString() ?? 'user',
        color: json['color']?.toString() ?? '',
        avatarUrl: json['avatarUrl']?.toString(),
        mic: json['mic'] != false,
        deaf: json['deaf'] == true,
        speaking: json['speaking'] == true,
        sharing: json['sharing'] == true,
      );
}
