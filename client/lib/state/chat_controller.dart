/// 频道聊天控制器：cursor 分页、发送（显式 UUIDv7 幂等键）与删除。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/async_controller.dart';

class ChatController extends AsyncController {
  ChatController(super.session, {required this.channelId});

  static const int pageLimit = 20;

  final String channelId;

  final List<ChatMessage> _messages = <ChatMessage>[];
  List<ChatMessage> get messages => List<ChatMessage>.unmodifiable(_messages);

  String? _nextCursor;
  bool _hasMore = false;
  bool _loadingMore = false;
  bool get hasMore => _hasMore;
  bool get loadingMore => _loadingMore;

  String? _pendingIdempotencyKey;
  String? _pendingContent;
  bool _refreshingLatest = false;

  /// 最近一次发送实际使用的幂等键（用于测试与诊断，不含任何凭据）。
  String? get lastIdempotencyKey => _pendingIdempotencyKey;

  /// 发送失败后仍待重试的内容；成功后清空。
  ///
  /// 发送失败时保留内容与幂等键，界面据此提供“重试发送”，重试不会产生
  /// 重复消息。
  String? get pendingContent => _pendingContent;

  /// 下一条待发送消息绑定的附件 ID（v1 最多 1 个）。
  String? _pendingAttachmentId;
  String? get pendingAttachmentId => _pendingAttachmentId;

  void attachPendingAttachment(String? attachmentId) {
    _pendingAttachmentId = attachmentId;
    notifyListeners();
  }

  Future<void> load() async {
    beginLoading();
    final Result<Page<ChatMessage>> result =
        await session.client.chat.listMessages(channelId, limit: pageLimit);
    result.when(
      success: (Page<ChatMessage> page) {
        _messages
          ..clear()
          ..addAll(page.items);
        _nextCursor = page.nextCursor;
        _hasMore = page.hasMore;
        applyLoaded(isEmpty: _messages.isEmpty);
      },
      failure: applyFailure,
    );
  }

  /// 收到同房间成员的数据通道提醒后，静默拉取最新一页并按 messageId 去重合并。
  ///
  /// 不改变当前分页游标：已加载的旧消息和“加载更多”仍可继续使用。
  Future<void> refreshLatest() async {
    if (_refreshingLatest || status.isBusy || actionBusy) {
      return;
    }
    _refreshingLatest = true;
    final Result<Page<ChatMessage>> result =
        await session.client.chat.listMessages(channelId, limit: pageLimit);
    _refreshingLatest = false;
    result.when(
      success: (Page<ChatMessage> page) {
        final Set<String> known = <String>{
          for (final ChatMessage message in _messages) message.messageId,
        };
        final List<ChatMessage> fresh = <ChatMessage>[
          for (final ChatMessage message in page.items)
            if (!known.contains(message.messageId)) message,
        ];
        if (fresh.isEmpty) {
          return;
        }
        final bool wasEmpty = _messages.isEmpty;
        _messages.insertAll(0, fresh);
        if (wasEmpty) {
          _nextCursor = page.nextCursor;
          _hasMore = page.hasMore;
        }
        applyLoaded(isEmpty: false);
      },
      // 实时刷新失败不打扰用户；下一次信号或手动刷新会重试。
      failure: (Object _) {},
    );
  }

  Future<void> loadMore() async {
    final String? cursor = _nextCursor;
    if (cursor == null || _loadingMore || status.isBusy) {
      return;
    }
    _loadingMore = true;
    notifyListeners();
    final Result<Page<ChatMessage>> result = await session.client.chat.listMessages(
      channelId,
      cursor: cursor,
      limit: pageLimit,
    );
    _loadingMore = false;
    result.when(
      success: (Page<ChatMessage> page) {
        _messages.addAll(page.items);
        _nextCursor = page.nextCursor;
        _hasMore = page.hasMore;
        applyLoaded(isEmpty: _messages.isEmpty);
      },
      failure: applyFailure,
    );
  }

  /// 发送消息。同一内容首次尝试生成 UUIDv7 幂等键；失败后重试将复用
  /// 同一键，避免重复投递；内容变化时换新键。成功返回消息，失败返回 null。
  Future<ChatMessage?> send(String content) async {
    if (content.trim().isEmpty) {
      return null;
    }
    if (_pendingContent != content) {
      _pendingContent = content;
      _pendingIdempotencyKey = generateUuidV7();
    }
    final String idempotencyKey = _pendingIdempotencyKey!;
    beginAction();
    final String? attachmentId = _pendingAttachmentId;
    final Result<ChatMessage> result = await session.client.chat.postMessage(
      channelId,
      PostMessageRequest(
        content: content,
        attachmentIds: attachmentId == null
            ? const <String>[]
            : <String>[attachmentId],
      ),
      idempotencyKey: idempotencyKey,
    );
    ChatMessage? message;
    result.when(
      success: (ChatMessage value) {
        message = value;
        // 消息列表统一“最新在前”，发送成功后插到顶部并保持最新可见。
        _messages.insert(0, value);
        _pendingIdempotencyKey = null;
        _pendingContent = null;
        _pendingAttachmentId = null;
        endAction();
      },
      // 发送失败保留已加载的消息列表，仅行内提示并提供重试。
      failure: applyActionError,
    );
    return message;
  }

  /// 删除消息（作者或管理员，由服务端校验）。
  Future<bool> delete(String messageId) async {
    beginAction();
    final Result<void> result =
        await session.client.chat.deleteMessage(channelId, messageId);
    bool ok = false;
    result.when(
      success: (_) {
        ok = true;
        _messages.removeWhere((ChatMessage m) => m.messageId == messageId);
        endAction();
      },
      failure: applyActionFailure,
    );
    return ok;
  }
}
