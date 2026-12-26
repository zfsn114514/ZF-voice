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
            if (request.uri.path == '/v1/servers/mine') {
              return jsonResponse(pageBody(<Object?>[]));
            }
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

    group('mine（我的服务器）', () {
      Map<String, Object?> mineItem({String role = 'owner', String status = 'online'}) {
        final Map<String, Object?> server = Map<String, Object?>.from(
          loadExampleJson('server'),
        );
        server['status'] = status;
        return <String, Object?>{'server': server, 'role': role};
      }

      SendHandler router({
        Map<String, Object?>? mineBody,
        int mineStatus = 200,
        String? mineError,
        int discoverStatus = 200,
      }) {
        return (ApiHttpRequest request) {
          final String path = request.uri.path;
          if (path == '/v1/servers/mine') {
            if (mineError != null) {
              return errorResponse(mineError, 'mine failed', statusCode: mineStatus);
            }
            return jsonResponse(mineBody!, statusCode: mineStatus);
          }
          if (path == '/v1/servers') {
            return jsonResponse(pageBody(<Object?>[]), statusCode: discoverStatus);
          }
          return errorResponse('not_found', 'unexpected path $path', statusCode: 404);
        };
      }

      test('成功返回我的服务器并解析角色与离线状态', () async {
        final ServersController controller = ServersController(
          await loggedInController(
            onSend: router(
              mineBody: pageBody(<Object?>[
                mineItem(role: 'admin', status: 'offline'),
              ]),
            ),
          ),
        );

        await controller.load();

        expect(controller.mineItems, hasLength(1));
        expect(controller.mineStatus, ViewStatus.ready);
        expect(controller.mineItems.first.role, ServerRole.admin);
        expect(controller.mineItems.first.server.status, ServerStatus.offline);
        // 公开发现列表独立成功，不受 mine 影响。
        expect(controller.status, ViewStatus.empty);
      });

      test('mine 空列表进入 empty 状态', () async {
        final ServersController controller = ServersController(
          await loggedInController(
            onSend: router(mineBody: pageBody(<Object?>[])),
          ),
        );

        await controller.load();

        expect(controller.mineStatus, ViewStatus.empty);
        expect(controller.mineItems, isEmpty);
      });

      test('mine 失败不把公开发现列表变为错误态', () async {
        final ServersController controller = ServersController(
          await loggedInController(
            onSend: router(
              mineError: 'service_unavailable',
              mineStatus: 503,
            ),
          ),
        );

        await controller.load();

        expect(controller.mineStatus, ViewStatus.error);
        expect(controller.mineErrorText, contains('mine failed'));
        expect(controller.status, ViewStatus.empty);
      });

      test('mine 返回 401 时标记 unauthorized 并清空本地会话', () async {
        final ServersController controller = ServersController(
          await loggedInController(
            onSend: router(
              mineError: 'unauthorized',
              mineStatus: 401,
            ),
          ),
        );

        await controller.load();

        expect(controller.mineStatus, ViewStatus.unauthorized);
        expect(controller.session.isAuthenticated, isFalse);
      });

      test('loadMine 单独刷新我的服务器', () async {
        bool first = true;
        final ServersController controller = ServersController(
          await loggedInController(
            onSend: (ApiHttpRequest request) {
              if (request.uri.path == '/v1/servers/mine') {
                if (first) {
                  first = false;
                  return errorResponse(
                    'service_unavailable',
                    'mine failed',
                    statusCode: 503,
                  );
                }
                return jsonResponse(pageBody(<Object?>[mineItem()]));
              }
              return jsonResponse(pageBody(<Object?>[]));
            },
          ),
        );

        await controller.load();
        expect(controller.mineStatus, ViewStatus.error);

        await controller.loadMine();

        expect(controller.mineStatus, ViewStatus.ready);
        expect(controller.mineItems, hasLength(1));
      });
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
