import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/servers_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

import 'controller_test_support.dart';

void main() {
  group('ServersController', () {
    test('分页加载并加载更多', () async {
      final Map<String, Object?> summary = loadExampleJson('serverSummary');
      final List<String> cursors = <String>[];
      final ServersController controller = ServersController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            final String? cursor = request.uri.queryParameters['cursor'];
            cursors.add(cursor ?? '<first>');
            if (cursor == null) {
              return jsonResponse(
                pageBody(<Object?>[summary], nextCursor: 'cursor-page-2', hasMore: true),
              );
            }
            return jsonResponse(pageBody(<Object?>[summary], hasMore: false));
          },
        ),
      );

      await controller.load();
      expect(controller.status, ViewStatus.ready);
      expect(controller.items, hasLength(1));
      expect(controller.hasMore, isTrue);

      await controller.loadMore();
      expect(controller.items, hasLength(2));
      expect(controller.hasMore, isFalse);
      expect(cursors, <String>['<first>', 'cursor-page-2']);
    });

    test('空列表进入 empty 状态', () async {
      final ServersController controller = ServersController(
        await loggedInController(
          onSend: (ApiHttpRequest request) => jsonResponse(pageBody(<Object?>[])),
        ),
      );

      await controller.load();

      expect(controller.status, ViewStatus.empty);
    });

    test('401 时标记 unauthorized 并清空本地会话', () async {
      final ServersController controller = ServersController(
        await loggedInController(
          onSend: (ApiHttpRequest request) => errorResponse(
            'unauthorized',
            'session revoked',
            statusCode: 401,
          ),
        ),
      );

      await controller.load();

      expect(controller.status, ViewStatus.unauthorized);
      expect(controller.session.isAuthenticated, isFalse);
    });

    test('限流进入 rateLimited 状态并保留 Retry-After', () async {
      final ServersController controller = ServersController(
        await loggedInController(
          onSend: (ApiHttpRequest request) => errorResponse(
            'rate_limited',
            'slow down',
            statusCode: 429,
            headers: <String, String>{'retry-after': '12'},
          ),
        ),
      );

      await controller.load();

      expect(controller.status, ViewStatus.rateLimited);
      expect(controller.errorText, contains('请在 12 秒后重试'));
    });

    test('搜索按名称与区域过滤，清空后恢复全部', () async {
      final Map<String, Object?> first = loadExampleJson('serverSummary');
      final Map<String, Object?> second = Map<String, Object?>.from(first)
        ..['serverId'] = '019a0000-0000-7000-8000-000000000009'
        ..['name'] = '柏林语音站'
        ..['region'] = 'eu-central';
      final ServersController controller = ServersController(
        await loggedInController(
          onSend: (ApiHttpRequest request) => jsonResponse(
            pageBody(<Object?>[first, second]),
          ),
        ),
      );
      await controller.load();

      controller.setQuery('柏林');
      expect(controller.visibleItems, hasLength(1));
      expect(controller.visibleItems.single.name, '柏林语音站');

      controller.setQuery('eu-');
      expect(controller.visibleItems, hasLength(1));

      controller.setQuery('  ');
      expect(controller.visibleItems, hasLength(2));
      expect(controller.query, isEmpty);
    });

    test('创建服务器返回一次性注册结果', () async {
      final ServersController controller = ServersController(
        await loggedInController(
          onSend: (ApiHttpRequest request) =>
              jsonResponse(loadExampleJson('serverEnrollment')),
        ),
      );

      final ServerEnrollmentResult? result = await controller.create(
        name: 'My Server',
      );

      expect(result, isNotNull);
      expect(result!.server.name, isNotEmpty);
      expect(controller.actionBusy, isFalse);
    });
  });
}
