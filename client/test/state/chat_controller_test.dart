import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/chat_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

import 'controller_test_support.dart';

const String kChannelId = '019a0000-0000-7000-8000-000000000004';

void main() {
  group('ChatController', () {
    test('发送消息携带 UUIDv7 幂等键', () async {
      final List<String?> keys = <String?>[];
      final ChatController controller = ChatController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            keys.add(request.headers[ContractHeaders.idempotencyKey]);
            return jsonResponse(loadExampleJson('message'));
          },
        ),
        channelId: kChannelId,
      );

      final ChatMessage? sent = await controller.send('你好');

      expect(sent, isNotNull);
      expect(keys, hasLength(1));
      expect(keys.single, isNotNull);
      expect(isUuidV7(keys.single!), isTrue);
      expect(controller.messages, hasLength(1));
    });

    test('发送成功后新消息插到列表最前，保持最新在前', () async {
      final Map<String, Object?> newest = loadExampleJson('message')
        ..['messageId'] = '019a0000-0000-7000-8000-0000000000c1'
        ..['content'] = '最新一条';
      final ChatController controller = ChatController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            if (request.method == 'GET') {
              return jsonResponse(pageBody(<Object?>[
                loadExampleJson('message'),
              ]));
            }
            return jsonResponse(newest);
          },
        ),
        channelId: kChannelId,
      );
      await controller.load();

      await controller.send('最新一条');

      expect(controller.messages.first.messageId,
          '019a0000-0000-7000-8000-0000000000c1');
      expect(controller.messages, hasLength(2));
    });

    test('同一内容失败后重试复用同一幂等键，内容变化则换键', () async {
      final List<String?> keys = <String?>[];
      bool failNext = true;
      final ChatController controller = ChatController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            keys.add(request.headers[ContractHeaders.idempotencyKey]);
            if (failNext) {
              failNext = false;
              return errorResponse('service_unavailable', 'upstream', statusCode: 503);
            }
            return jsonResponse(loadExampleJson('message'));
          },
        ),
        channelId: kChannelId,
      );

      final ChatMessage? first = await controller.send('重试内容');
      expect(first, isNull);
      expect(controller.status, isNot(ViewStatus.error), reason: '发送失败不应把列表打成整页错误态');
      expect(controller.errorText, isNotNull);
      expect(controller.pendingContent, '重试内容');

      final ChatMessage? second = await controller.send('重试内容');
      expect(second, isNotNull);
      expect(controller.pendingContent, isNull, reason: '成功后不再保留待重试内容');
      expect(keys[0], keys[1]);

      await controller.send('另一条内容');
      expect(keys[2], isNot(keys[1]));
    });

    test('附件 ID 随消息发送且成功后清空待发附件', () async {
      final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];
      final ChatController controller = ChatController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            bodies.add(decodeJsonBody(request));
            return jsonResponse(loadExampleJson('message'));
          },
        ),
        channelId: kChannelId,
      );
      controller.attachPendingAttachment('019a0000-0000-7000-8000-000000000006');

      await controller.send('带附件');

      expect(bodies.single['attachmentIds'], <String>['019a0000-0000-7000-8000-000000000006']);
      expect(controller.pendingAttachmentId, isNull);
    });

    test('删除消息后从列表移除', () async {
      final ChatController controller = ChatController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            if (request.method == 'GET') {
              return jsonResponse(
                pageBody(<Object?>[loadExampleJson('message')]),
              );
            }
            return jsonResponse(null, statusCode: 204);
          },
        ),
        channelId: kChannelId,
      );

      await controller.load();
      expect(controller.messages, hasLength(1));

      final bool ok = await controller.delete(controller.messages.single.messageId);

      expect(ok, isTrue);
      expect(controller.messages, isEmpty);
    });

    test('cursor 分页加载更多', () async {
      final List<String?> cursors = <String?>[];
      final ChatController controller = ChatController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            cursors.add(request.uri.queryParameters['cursor']);
            final bool first = request.uri.queryParameters['cursor'] == null;
            return jsonResponse(
              pageBody(
                <Object?>[loadExampleJson('message')],
                nextCursor: first ? 'older-page' : null,
                hasMore: first,
              ),
            );
          },
        ),
        channelId: kChannelId,
      );

      await controller.load();
      await controller.loadMore();

      expect(controller.messages, hasLength(2));
      expect(cursors, <String?>[null, 'older-page']);
      expect(controller.hasMore, isFalse);
    });

    test('refreshLatest 合并最新消息并按 messageId 去重', () async {
      int calls = 0;
      Map<String, Object?> message(String id, String content) {
        return <String, Object?>{
          ...(loadExampleJson('message') as Map).cast<String, Object?>(),
          'messageId': id,
          'content': content,
        };
      }

      final ChatController controller = ChatController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            calls += 1;
            if (calls == 1) {
              return jsonResponse(
                pageBody(<Object?>[
                  message('019a0000-0000-7000-8000-000000000005', '旧消息'),
                ]),
              );
            }
            return jsonResponse(
              pageBody(<Object?>[
                message('019a0000-0000-7000-8000-000000000007', '新消息'),
                message('019a0000-0000-7000-8000-000000000005', '旧消息'),
              ]),
            );
          },
        ),
        channelId: kChannelId,
      );

      await controller.load();
      await controller.refreshLatest();
      expect(
        controller.messages.map((ChatMessage m) => m.content),
        <String>['新消息', '旧消息'],
      );

      await controller.refreshLatest();
      expect(controller.messages, hasLength(2));
    });
  });
}
