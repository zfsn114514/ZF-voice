/// 服务器详情：创建频道表单的本地校验与服务端失败保留。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/server_detail_page.dart';

import '../state/controller_test_support.dart';

const String kServerId = '019a0000-0000-7000-8000-000000000003';

void main() {
  testWidgets('创建频道先本地校验，服务端失败时保留弹窗与输入', (
    WidgetTester tester,
  ) async {
    final List<ApiHttpRequest> creates = <ApiHttpRequest>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/servers/$kServerId' && request.method == 'GET') {
          return jsonResponse(loadExampleJson('server'));
        }
        if (path == '/v1/servers/$kServerId/channels') {
          if (request.method == 'POST') {
            creates.add(request);
            return errorResponse(
              'validation_error',
              '频道名称已存在',
              statusCode: 400,
            );
          }
          return jsonResponse(pageBody(<Object?>[]));
        }
        return errorResponse('not_found', 'unexpected $path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    tester.view.physicalSize = const Size(1000, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: ServerDetailPage(
          session: session,
          serverId: kServerId,
          serverName: "Alice's Voice Server",
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('server-id')), findsOneWidget);
    expect(find.text(kServerId), findsOneWidget);
    await tester.tap(find.byKey(const Key('copy-server-id')));
    await tester.pumpAndSettle();
    expect(find.text('服务器 ID 已复制'), findsOneWidget);

    await tester.tap(find.byKey(const Key('create-channel-button')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('channel-create-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('频道名称需为 1..64 个字符'), findsOneWidget);
    expect(creates, isEmpty);
    expect(find.byKey(const Key('channel-create-confirm')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('channel-name')), 'general');
    await tester.enterText(find.byKey(const Key('channel-password')), 'short');
    await tester.tap(find.byKey(const Key('channel-create-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('频道密码需为 8..128 个字符'), findsOneWidget);
    expect(creates, isEmpty);

    await tester.enterText(
      find.byKey(const Key('channel-password')),
      'long-enough-password',
    );
    await tester.enterText(find.byKey(const Key('channel-max-members')), '0');
    await tester.tap(find.byKey(const Key('channel-create-confirm')));
    await tester.pumpAndSettle();
    expect(find.text('人数上限需为正整数'), findsOneWidget);
    expect(creates, isEmpty);

    await tester.enterText(find.byKey(const Key('channel-max-members')), '25');
    await tester.tap(find.byKey(const Key('channel-create-confirm')));
    await tester.pumpAndSettle();

    expect(creates, hasLength(1));
    expect(find.byKey(const Key('channel-create-confirm')), findsOneWidget);
    expect(find.byKey(const Key('channel-create-error')), findsOneWidget);
    expect(find.byKey(const Key('channel-name')), findsOneWidget);
  });

  testWidgets('编辑服务器本地校验名称、简介与区域', (WidgetTester tester) async {
    final List<ApiHttpRequest> updates = <ApiHttpRequest>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/servers/$kServerId') {
          if (request.method == 'PATCH') {
            updates.add(request);
          }
          return jsonResponse(loadExampleJson('server'));
        }
        if (path == '/v1/servers/$kServerId/channels') {
          return jsonResponse(pageBody(<Object?>[]));
        }
        return errorResponse('not_found', 'unexpected $path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ServerDetailPage(
          session: session,
          serverId: kServerId,
          serverName: "Alice's Voice Server",
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('server-edit')));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('server-edit-name')), '');
    await tester.tap(find.byKey(const Key('server-edit-save')));
    await tester.pumpAndSettle();
    expect(find.text('服务器名称需为 1..64 个字符'), findsOneWidget);
    expect(find.byKey(const Key('server-edit-save')), findsOneWidget);
    expect(updates, isEmpty);

    await tester.enterText(
      find.byKey(const Key('server-edit-name')),
      'Renamed Server',
    );
    await tester.enterText(
      find.byKey(const Key('server-edit-description')),
      'x' * 501,
    );
    await tester.tap(find.byKey(const Key('server-edit-save')));
    await tester.pumpAndSettle();
    expect(find.text('简介不能超过 500 个字符'), findsOneWidget);
    expect(updates, isEmpty);

    await tester.enterText(
      find.byKey(const Key('server-edit-description')),
      'ok',
    );
    await tester.enterText(
      find.byKey(const Key('server-edit-region')),
      'r' * 33,
    );
    await tester.tap(find.byKey(const Key('server-edit-save')));
    await tester.pumpAndSettle();
    expect(find.text('区域不能超过 32 个字符'), findsOneWidget);
    expect(updates, isEmpty);
  });

  testWidgets('服主可轮换主机令牌并看到一次性新令牌', (WidgetTester tester) async {
    int rotations = 0;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/servers/$kServerId') {
          return jsonResponse(loadExampleJson('server'));
        }
        if (path == '/v1/servers/$kServerId/channels') {
          return jsonResponse(pageBody(<Object?>[]));
        }
        if (path == '/v1/servers/$kServerId/rotate-host-token' &&
            request.method == 'POST') {
          rotations++;
          return jsonResponse(loadExampleJson('hostTokenRotation'));
        }
        return errorResponse('not_found', 'unexpected $path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: ServerDetailPage(
          session: session,
          serverId: kServerId,
          serverName: "Alice's Voice Server",
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('rotate-host-token-button')), findsOneWidget);
    await tester.tap(find.byKey(const Key('rotate-host-token-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('rotate-host-token-confirm')), findsOneWidget);
    await tester.tap(find.byKey(const Key('rotate-host-token-confirm')));
    await tester.pumpAndSettle();

    expect(rotations, 1);
    expect(find.byKey(const Key('rotated-host-token-dialog')), findsOneWidget);
    expect(
      find.text('rotated-host-token-example-0123456789abcdef'),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('rotate-host-token-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('rotated-host-token-dialog')), findsNothing);
  });
}
