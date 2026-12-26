/// 服务器发现页：创建服务器表单校验与服务端失败保留。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/servers_controller.dart';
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
}
