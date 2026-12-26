/// 频道控制器：删除成功后从列表移除，失败保留原列表。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/channels_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

import 'controller_test_support.dart';

const String kServerId = '019a0000-0000-7000-8000-000000000003';
const String kChannelId = '019a0000-0000-7000-8000-000000000004';

Map<String, Object?> _channelJson() {
  return <String, Object?>{
    'channelId': kChannelId,
    'serverId': kServerId,
    'name': 'general',
    'topic': null,
    'visibility': 'public',
    'passwordRequired': false,
    'whitelistEnabled': false,
    'maxMembers': 50,
    'createdBy': '019a0000-0000-7000-8000-000000000001',
    'createdAt': '2026-12-25T08:00:00.000000000Z',
    'updatedAt': '2026-12-25T08:05:00.000000000Z',
  };
}

void main() {
  test('删除成功后移除频道并结束忙碌状态', () async {
    int deletes = 0;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/channels' &&
            request.method == 'GET') {
          return jsonResponse(<String, Object?>{
            'items': <Object?>[_channelJson()],
            'nextCursor': null,
            'hasMore': false,
          });
        }
        if (request.uri.path == '/v1/channels/$kChannelId' &&
            request.method == 'DELETE') {
          deletes++;
          return jsonResponse(<String, Object?>{});
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    final ChannelsController controller = ChannelsController(session);
    addTearDown(controller.dispose);
    await controller.load(kServerId);
    expect(controller.items, hasLength(1));

    final bool ok = await controller.deleteChannel(kChannelId);

    expect(ok, isTrue);
    expect(deletes, 1);
    expect(controller.items, isEmpty);
    expect(controller.actionBusy, isFalse);
    expect(controller.status, ViewStatus.ready);
  });

  test('删除失败时保留频道并记录错误', () async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/channels' &&
            request.method == 'GET') {
          return jsonResponse(<String, Object?>{
            'items': <Object?>[_channelJson()],
            'nextCursor': null,
            'hasMore': false,
          });
        }
        if (request.method == 'DELETE') {
          return errorResponse(
            'forbidden',
            '只有服主或管理员可以删除频道',
            statusCode: 403,
          );
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    final ChannelsController controller = ChannelsController(session);
    addTearDown(controller.dispose);
    await controller.load(kServerId);

    final bool ok = await controller.deleteChannel(kChannelId);

    expect(ok, isFalse);
    expect(controller.items, hasLength(1));
    expect(controller.status, ViewStatus.error);
    expect(controller.errorText, contains('只有服主或管理员'));
    expect(controller.actionBusy, isFalse);
  });

  test('removeChannel 对不存在的 ID 不触发通知', () async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) => jsonResponse(<String, Object?>{
        'items': <Object?>[_channelJson()],
        'nextCursor': null,
        'hasMore': false,
      }),
    );
    addTearDown(session.dispose);

    final ChannelsController controller = ChannelsController(session);
    addTearDown(controller.dispose);
    await controller.load(kServerId);

    int notifications = 0;
    controller.addListener(() => notifications++);
    controller.removeChannel('019a0000-0000-7000-8000-0000000000ff');
    expect(notifications, 0);
    expect(controller.items, hasLength(1));

    controller.removeChannel(kChannelId);
    expect(notifications, 1);
    expect(controller.items, isEmpty);
  });

  test('搜索按名称与主题过滤频道', () async {
    final Map<String, Object?> second = _channelJson()
      ..['channelId'] = '019a0000-0000-7000-8000-0000000000aa'
      ..['name'] = '深夜电台'
      ..['topic'] = 'asmr 助眠';
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) => jsonResponse(<String, Object?>{
        'items': <Object?>[_channelJson(), second],
        'nextCursor': null,
        'hasMore': false,
      }),
    );
    addTearDown(session.dispose);

    final ChannelsController controller = ChannelsController(session);
    addTearDown(controller.dispose);
    await controller.load(kServerId);
    expect(controller.visibleItems, hasLength(2));

    controller.setQuery('电台');
    expect(controller.visibleItems.single.name, '深夜电台');

    controller.setQuery('ASMR');
    expect(controller.visibleItems.single.name, '深夜电台');

    controller.setQuery('general');
    expect(controller.visibleItems.single.name, 'general');

    controller.setQuery('');
    expect(controller.visibleItems, hasLength(2));
  });

  test('创建频道携带可选人数上限', () async {
    Map<String, Object?>? body;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/channels' &&
            request.method == 'POST') {
          body = decodeJsonBody(request);
          return jsonResponse(<String, Object?>{
            ..._channelJson(),
            'name': '限量频道',
            'maxMembers': 25,
          });
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    final ChannelsController controller = ChannelsController(session);
    addTearDown(controller.dispose);

    final Channel? created = await controller.create(
      serverId: kServerId,
      name: '限量频道',
      visibility: ChannelVisibility.public,
      maxMembers: 25,
    );

    expect(created, isNotNull);
    expect(body!['maxMembers'], 25);
    expect(controller.items.single.maxMembers, 25);
  });
}
