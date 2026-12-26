/// 服务器发现页：创建服务器表单校验与服务端失败保留。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/servers_controller.dart';
import 'package:zfvoice_client/ui/server_detail_page.dart';
import 'package:zfvoice_client/ui/servers_page.dart';

import '../state/controller_test_support.dart';

void main() {
  testWidgets('创建服务器先本地校验，服务端拒绝时保留弹窗与输入', (
    WidgetTester tester,
  ) async {
    final List<ApiHttpRequest> creates = <ApiHttpRequest>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers') {
          if (request.method == 'POST') {
            creates.add(request);
            return errorResponse(
              'conflict',
              '服务器名称已存在',
              statusCode: 409,
            );
          }
          return jsonResponse(
            pageBody(<Object?>[loadExampleJson('serverSummary')]),
          );
        }
        return errorResponse(
          'not_found',
          'unexpected ${request.uri.path}',
          statusCode: 404,
        );
      },
    );
    addTearDown(session.dispose);
    final ServersController controller = ServersController(session);
    await controller.load();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ServersPage(session: session, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('create-server-button')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('server-create-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('服务器名称需为 1..64 个字符'), findsOneWidget);
    expect(creates, isEmpty);

    await tester.enterText(find.byKey(const Key('server-name')), 'My Server');
    await tester.enterText(
      find.byKey(const Key('server-description')),
      'x' * 501,
    );
    await tester.tap(find.byKey(const Key('server-create-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('简介不能超过 500 个字符'), findsOneWidget);
    expect(creates, isEmpty);

    await tester.enterText(
      find.byKey(const Key('server-description')),
      'A test server',
    );
    await tester.enterText(find.byKey(const Key('server-region')), 'r' * 33);
    await tester.tap(find.byKey(const Key('server-create-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('区域不能超过 32 个字符'), findsOneWidget);
    expect(creates, isEmpty);

    await tester.enterText(find.byKey(const Key('server-region')), 'cn-east');
    await tester.tap(find.byKey(const Key('server-create-confirm')));
    await tester.pumpAndSettle();

    expect(creates, hasLength(1));
    expect(find.byKey(const Key('server-create-confirm')), findsOneWidget);
    expect(find.byKey(const Key('server-create-error')), findsOneWidget);
    expect(find.byKey(const Key('server-name')), findsOneWidget);
  });

  testWidgets('通过服务器 ID 打开非公开服务器详情', (WidgetTester tester) async {
    final Map<String, Object?> server = loadExampleJson('server');
    final String serverId = server['serverId']! as String;
    int detailLoads = 0;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/servers') {
          return jsonResponse(pageBody(<Object?>[]));
        }
        if (path == '/v1/servers/$serverId') {
          detailLoads++;
          return jsonResponse(server);
        }
        if (path == '/v1/servers/$serverId/channels') {
          return jsonResponse(pageBody(<Object?>[]));
        }
        return errorResponse(
          'not_found',
          'unexpected $path',
          statusCode: 404,
        );
      },
    );
    addTearDown(session.dispose);
    final ServersController controller = ServersController(session);
    await controller.load();
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ServersPage(session: session, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('open-server-by-id')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('open-server-id-input')),
      'not-a-uuid',
    );
    await tester.tap(find.byKey(const Key('open-server-id-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的服务器 UUIDv7'), findsOneWidget);
    expect(detailLoads, 0);

    await tester.enterText(
      find.byKey(const Key('open-server-id-input')),
      serverId,
    );
    await tester.tap(find.byKey(const Key('open-server-id-confirm')));
    await tester.pumpAndSettle();

    expect(detailLoads, greaterThanOrEqualTo(1));
    expect(find.byType(ServerDetailPage), findsOneWidget);
  });

  testWidgets('离线服务器项可点击进入详情并展示离线提示', (WidgetTester tester) async {
    await _pumpServers(
      tester,
      onSend: _router(
        mineItems: <Object?>[_mineItem(status: 'offline', name: '离线主机')],
        channelsError: 'service_unavailable',
      ),
    );

    expect(find.text('主机离线'), findsOneWidget);

    await tester.tap(find.byKey(const Key('mine-server-$kOfflineServerId')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('server-offline-banner')), findsOneWidget);
    expect(
      find.text('主机离线，频道与语音可能不可用'),
      findsOneWidget,
    );
    // 频道列表失败仍独立展示错误与重试，不误报整页离线错误。
    expect(find.text('重试'), findsOneWidget);
  });

  testWidgets('mine 空态展示创建服务器按钮', (WidgetTester tester) async {
    await _pumpServers(tester, onSend: _router());

    expect(find.byKey(const Key('create-server-empty')), findsOneWidget);
    expect(find.text('暂无自己拥有或加入的服务器'), findsOneWidget);
    expect(find.text('暂无公开服务器'), findsOneWidget);
  });

  testWidgets('在线项展示角色与在线徽标', (WidgetTester tester) async {
    await _pumpServers(
      tester,
      onSend: _router(
        mineItems: <Object?>[_mineItem(role: 'admin')],
      ),
    );

    expect(find.text('管理员'), findsOneWidget);
    expect(find.text('在线'), findsOneWidget);
  });
}

const String kOfflineServerId = '019a0000-0000-7000-8000-000000000003';

Map<String, Object?> _mineItem({
  String role = 'owner',
  String status = 'online',
  String name = "Alice's Voice Server",
}) {
  final Map<String, Object?> server = Map<String, Object?>.from(
    loadExampleJson('server'),
  );
  server['status'] = status;
  server['name'] = name;
  return <String, Object?>{'server': server, 'role': role};
}

SendHandler _router({
  List<Object?> mineItems = const <Object?>[],
  String? channelsError,
}) {
  return (ApiHttpRequest request) {
    final String path = request.uri.path;
    if (path == '/v1/servers/mine') {
      return jsonResponse(pageBody(mineItems));
    }
    if (path == '/v1/servers') {
      return jsonResponse(pageBody(<Object?>[]));
    }
    if (path.endsWith('/channels')) {
      if (channelsError != null) {
        return errorResponse(channelsError, 'channels failed', statusCode: 503);
      }
      return jsonResponse(pageBody(<Object?>[]));
    }
    return errorResponse('not_found', 'unexpected path $path', statusCode: 404);
  };
}

Future<(ServersController, List<ApiHttpRequest>)> _pumpServers(
  WidgetTester tester, {
  required SendHandler onSend,
}) async {
  final List<ApiHttpRequest> requests = <ApiHttpRequest>[];
  final AppSessionController session = await loggedInController(
    onSend: (ApiHttpRequest request) {
      requests.add(request);
      return onSend(request);
    },
  );
  addTearDown(session.dispose);
  final ServersController controller = ServersController(session);
  addTearDown(controller.dispose);
  await controller.load();

  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ServersPage(session: session, controller: controller),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (controller, requests);
}
