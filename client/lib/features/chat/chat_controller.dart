/// 聊天控制器：DO WebSocket 实时收发、本地 200 条落盘、未读累计、成员快照与
/// 管理员操作（踢人 / 禁言）。协议沿用站点 `voice-room.js`，不另造字段。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/config.dart';
import 'chat_models.dart';
import 'chat_socket.dart';
import 'message_cache.dart';

/// 传输工厂：生产环境用 `IOChatTransport.connect`，测试注入假实现。
/// 第二参为互信 JWT（票据链路失败时回退 Bearer 重试）。
typedef ChatTransportFactory = Future<ChatTransport> Function(
    String wsUrl, String? bearerToken);

/// 控制器对外通知（踢人 / 被踢 / 系统提示等）。
class ChatNotice {
  const ChatNotice({required this.kind, this.text});

  final String kind; // notice | error | kicked | forcedMute
  final String? text;
}

class ChatController extends ChangeNotifier {
  ChatController({
    required MessageCache cache,
    ChatTransportFactory? transportFactory,
  })  : _cache = cache,
        _transportFactory = transportFactory ??
            ((String url, String? token) =>
                IOChatTransport.connect(url, bearerToken: token));

  final MessageCache _cache;
  final ChatTransportFactory _transportFactory;

  ChatTransport? _transport;
  Timer? _pingTimer;

  String? _channelId;
  String? _selfId;
  String _selfRole = 'guest';

  /// 当前打开（可见）的频道；未在该频道时收到消息累计未读。
  String? _activeChannelId;

  final List<ChatMessage> _messages = <ChatMessage>[];
  final List<RoomMember> _members = <RoomMember>[];
  final Map<String, int> _unread = <String, int>{};

  bool _connecting = false;
  String? _lastError;
  ChatNotice? _lastNotice;
  bool _disposed = false;

  /// 服务端时钟与本地偏差（毫秒）；>5 分钟提示校准。
  Duration _clockSkew = Duration.zero;

  // ---- 状态只读 ----

  List<ChatMessage> get messages => List<ChatMessage>.unmodifiable(_messages);
  List<RoomMember> get members => List<RoomMember>.unmodifiable(_members);
  bool get isConnected => _transport != null && !_connecting;
  bool get isConnecting => _connecting;
  String? get lastError => _lastError;
  ChatNotice? get lastNotice => _lastNotice;
  String? get channelId => _channelId;

  /// 本地账号是否为管理员（仅管理员可踢人 / 禁言）。
  bool get canAdmin => _selfRole == 'admin';
  String get selfRole => _selfRole;

  /// 服务端时钟偏差超过 5 分钟时为 true，提示用户校准本机时间。
  bool get clockSkewWarning => _clockSkew.abs().inMinutes > 5;

  int unreadCount(String channelId) => _unread[channelId] ?? 0;
  int get totalUnread => _unread.values.fold<int>(0, (int a, int b) => a + b);

  /// 标记当前可见频道（进入聊天面板时调用）；清零其未读。
  void markActiveChannel(String? channelId) {
    _activeChannelId = channelId;
    if (channelId != null) {
      _unread[channelId] = 0;
      notifyListeners();
    }
  }

  /// 校验文本可发送；返回中文原因，null 表示通过。
  String? validationReason(String text) {
    final String trimmed = text.trim();
    if (trimmed.isEmpty) return '消息不能为空';
    if (trimmed.runes.length > AppConfig.maxMessageChars) {
      return '消息不能超过 ${AppConfig.maxMessageChars} 字';
    }
    return null;
  }

  // ---- 连接 ----

  Future<void> attach({
    required String channelId,
    required String wsUrl,
    String? selfId,
    String? bearerToken,
  }) async {
    await detach();
    _channelId = channelId;
    if (selfId != null && selfId.isNotEmpty) _selfId = selfId;
    _connecting = true;
    _lastError = null;
    notifyListeners();

    // 本地缓存先上屏，hello 历史到达后合并去重。
    await _loadLocalCache(channelId);

    try {
      final ChatTransport transport = await _transportFactory(wsUrl, bearerToken);
      _transport = transport;
      _connecting = false;
      _bindTransport(transport);
      _pingTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        _transport?.send(<String, Object?>{
          't': 'ping',
          'ts': DateTime.now().millisecondsSinceEpoch,
        });
      });
      notifyListeners();
    } catch (e) {
      _connecting = false;
      _lastError = '聊天连接失败：$e';
      notifyListeners();
    }
  }

  Future<void> detach() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    _transport?.close();
    _transport = null;
    _channelId = null;
    _connecting = false;
    _messages.clear();
    _members.clear();
    notifyListeners();
  }

  void _bindTransport(ChatTransport transport) {
    transport.events.listen(_onEvent);
    transport.done.then((_) {
      if (_disposed || !identical(transport, _transport)) return;
      _transport = null;
      _connecting = false;
      notifyListeners();
    });
  }

  Future<void> _loadLocalCache(String channelId) async {
    final List<StoredMessage> stored = await _cache.list(channelId);
    _messages
      ..clear()
      ..addAll(stored.map(_messageFromStored));
  }

  ChatMessage _messageFromStored(StoredMessage m) => ChatMessage(
        id: m.msgId,
        senderId: m.senderId,
        senderName: m.senderName,
        color: m.color,
        avatarUrl: m.avatarUrl,
        text: m.body,
        attachment: m.fileId == null
            ? null
            : ChatAttachment(
                id: m.fileId!,
                name: m.fileName ?? '附件',
                size: m.fileSize ?? 0,
                type: m.fileType ?? 'application/octet-stream',
              ),
        ts: m.createdAt,
        isSelf: m.senderId == _selfId,
      );

  // ---- 事件处理 ----

  void _onEvent(Map<String, Object?> payload) {
    if (_disposed) return;
    final String? type = payload['t']?.toString();
    switch (type) {
      case 'hello':
        _onHello(payload);
      case 'chat':
        _onChat(payload);
      case 'members':
        _onMembers(payload);
      case 'notice':
        _lastNotice = ChatNotice(kind: 'notice', text: payload['text']?.toString());
        notifyListeners();
      case 'error':
        _lastNotice = ChatNotice(kind: 'error', text: payload['text']?.toString());
        notifyListeners();
      case 'forcedMute':
        _lastNotice = ChatNotice(
            kind: 'forcedMute', text: payload['by']?.toString());
        notifyListeners();
      case 'kicked':
        _lastNotice = ChatNotice(kind: 'kicked', text: payload['reason']?.toString());
        notifyListeners();
      case 'pong':
        break;
      default:
        break;
    }
  }

  void _onHello(Map<String, Object?> payload) {
    final Object? self = payload['self'];
    if (self is Map<String, Object?>) {
      _selfRole = self['role']?.toString() ?? _selfRole;
      if (self['id']?.toString() case final String id when id.isNotEmpty) {
        _selfId = id;
      }
    }
    final Object? serverTime = payload['serverTime'];
    if (serverTime is int) {
      _clockSkew = Duration(milliseconds: DateTime.now().millisecondsSinceEpoch - serverTime);
    }
    final Object? members = payload['members'];
    if (members is List) _applyMembers(members);
    final Object? chat = payload['chat'];
    if (chat is List) {
      for (final Object? raw in chat) {
        if (raw is Map<String, Object?>) _mergeHistory(raw);
      }
    }
    notifyListeners();
  }

  void _onMembers(Map<String, Object?> payload) {
    final Object? members = payload['members'];
    if (members is List) _applyMembers(members);
    notifyListeners();
  }

  void _applyMembers(List<Object?> members) {
    _members
      ..clear()
      ..addAll(members
          .whereType<Map<Object?, Object?>>()
          .map((Object? m) => RoomMember.fromWs(Map<String, Object?>.from(m as Map<Object?, Object?>))));
  }

  void _mergeHistory(Map<String, Object?> json) {
    final ChatMessage msg = ChatMessage.fromWs(json, _selfId ?? '');
    if (_messages.any((ChatMessage m) => m.id == msg.id)) return;
    _messages.add(msg);
    _messages.sort((ChatMessage a, ChatMessage b) => a.ts - b.ts);
    while (_messages.length > AppConfig.messageCacheLimitPerChannel) {
      _messages.removeAt(0);
    }
  }

  Future<void> _onChat(Map<String, Object?> json) async {
    final ChatMessage msg = ChatMessage.fromWs(json, _selfId ?? '');
    if (_messages.any((ChatMessage m) => m.id == msg.id)) return;
    _messages.add(msg);
    _messages.sort((ChatMessage a, ChatMessage b) => a.ts - b.ts);
    while (_messages.length > AppConfig.messageCacheLimitPerChannel) {
      _messages.removeAt(0);
    }

    if (_channelId != null) {
      await _cache.upsert(_toStored(msg, _channelId!));
    }

    if (!msg.isSelf && _activeChannelId != _channelId) {
      final String id = _channelId ?? '';
      if (id.isNotEmpty) _unread[id] = (_unread[id] ?? 0) + 1;
    }
    notifyListeners();
  }

  StoredMessage _toStored(ChatMessage m, String channelId) => StoredMessage(
        channelId: channelId,
        msgId: m.id,
        senderId: m.senderId,
        senderName: m.senderName,
        createdAt: m.ts,
        kind: m.hasAttachment ? MessageKind.attachment : MessageKind.text,
        body: m.text,
        fileId: m.attachment?.id,
        color: m.color,
        avatarUrl: m.avatarUrl,
        fileName: m.attachment?.name,
        fileSize: m.attachment?.size,
        fileType: m.attachment?.type,
      );

  // ---- 上行 ----

  /// 发送文本（可带已上传附件）。返回 null 成功，否则为中文原因。
  String? sendText(String text, {ChatAttachment? attachment}) {
    final String? reason = validationReason(text);
    if (reason != null) return reason;
    if (_transport == null) return '尚未加入房间';
    _transport!.send(<String, Object?>{
      't': 'chat',
      'text': text.trim(),
      if (attachment != null)
        'file': <String, Object?>{
          'id': attachment.id,
          'name': attachment.name,
          'size': attachment.size,
          'type': attachment.type,
        },
    });
    return null;
  }

  /// 踢人（仅管理员；无权限调用前应先用 [canAdmin] 禁用菜单）。
  void kickMember(String memberId) {
    if (!canAdmin || _transport == null) return;
    _transport!.send(<String, Object?>{'t': 'kick', 'userId': memberId});
  }

  /// 禁言 / 解除禁言（仅管理员；站点服务端据此置 mic=false）。
  void muteMember(String memberId) {
    if (!canAdmin || _transport == null) return;
    _transport!.send(<String, Object?>{'t': 'mute', 'userId': memberId});
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _pingTimer?.cancel();
    _transport?.close();
    super.dispose();
  }
}
