/// 频道聊天消息 API（`docs/contracts/paths/chat.yaml`，3 个端点）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';

class ChatApi {
  ChatApi(this._call);

  final ApiCaller _call;

  /// `GET /v1/channels/{channelId}/messages`：频道消息（cursor 分页）。
  Future<Result<Page<ChatMessage>>> listMessages(
    String channelId, {
    String? cursor,
    int? limit,
  }) {
    return _call<Page<ChatMessage>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/channels/${requireUuid(channelId, 'channelId')}/messages',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.optional,
      ),
      (Object? raw) => Page<ChatMessage>.fromJson(
        raw,
        parseItem: (Object? item) => ChatMessage.fromJson(item, path: 'messages[]'),
        path: 'messages',
      ),
    );
  }

  /// `POST /v1/channels/{channelId}/messages`：发送消息（≤500 字符，v1 最多 1 个附件）。
  Future<Result<ChatMessage>> postMessage(
    String channelId,
    PostMessageRequest request, {
    String? idempotencyKey,
  }) {
    return _call<ChatMessage>(
      () {
        final String id = requireUuid(channelId, 'channelId');
        requireLength(request.content, 'content', min: 1, max: Contract.maxMessageLength);
        requireUuidList(request.attachmentIds, 'attachmentIds', maxItems: 1);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/channels/$id/messages',
          body: request.toJson(),
          auth: AuthRequirement.optional,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => ChatMessage.fromJson(raw, path: 'message'),
    );
  }

  /// `DELETE /v1/channels/{channelId}/messages/{messageId}`：删除消息（作者或管理员）。
  Future<Result<void>> deleteMessage(String channelId, String messageId) {
    return _call<void>(
      () => ApiRequestSpec(
        method: 'DELETE',
        path: '/v1/channels/${requireUuid(channelId, 'channelId')}'
            '/messages/${requireUuid(messageId, 'messageId')}',
        auth: AuthRequirement.required,
      ),
      (Object? _) {},
    );
  }
}
