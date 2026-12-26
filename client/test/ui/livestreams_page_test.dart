/// 直播广场：结束直播二次确认并刷新列表。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/livestreams_controller.dart';
import 'package:zfvoice_client/ui/livestreams_page.dart';

import '../state/controller_test_support.dart';

void main() {
  testWidgets('详情弹窗可结束直播并在确认后刷新列表', (WidgetTester tester) async {
    final Map<String, Object?> livestream = loadExampleJson('livestream');
    final String livestreamId = livestream['livestreamId']! as String;
    bool ended = false;
    int ends = 0;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/livestreams' && request.method == 'GET') {
          return jsonResponse(<String, Object?>{
            'items': <Object?>[if (!ended) livestream],
            'nextCursor': null,
            'hasMore': false,
          });
        }
        if (path == '/v1/livestreams/$livestreamId/end') {
          ends++;
          ended = true;
          return jsonResponse(<String, Object?>{});
        }
        if (path == '/v1/livestreams/$livestreamId') {
          return jsonResponse(livestream);
        }
        return errorResponse('not_found', 'unexpected path $path',
            statusCode: 404);
      },
    );
    addTearDown(session.dispose);
    final LivestreamsController controller = LivestreamsController(session);
    addTearDown(controller.dispose);
    await controller.load();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LivestreamsPage(session: session, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(Key('livestream-$livestreamId')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('livestream-end')), findsOneWidget);

    await tester.tap(find.byKey(const Key('livestream-end')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('livestream-end-confirm')));
    await tester.pumpAndSettle();

    expect(ends, 1);
    expect(find.text('直播已结束'), findsOneWidget);
    expect(find.byKey(Key('livestream-$livestreamId')), findsNothing);
  });

  testWidgets('详情可直接进入该服务器的开播审批页', (WidgetTester tester) async {
    final Map<String, Object?> livestream = loadExampleJson('livestream');
    final String livestreamId = livestream['livestreamId']! as String;
    final String serverId = livestream['serverId']! as String;
    int requestLists = 0;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/livestreams' && request.method == 'GET') {
          return jsonResponse(<String, Object?>{
            'items': <Object?>[livestream],
            'nextCursor': null,
            'hasMore': false,
          });
        }
        if (path == '/v1/livestreams/$livestreamId') {
          return jsonResponse(livestream);
        }
        if (path == '/v1/servers/$serverId/livestream-requests') {
          requestLists++;
          return jsonResponse(<String, Object?>{
            'items': <Object?>[],
            'nextCursor': null,
            'hasMore': false,
          });
        }
        return errorResponse('not_found', 'unexpected path $path',
            statusCode: 404);
      },
    );
    addTearDown(session.dispose);
    final LivestreamsController controller = LivestreamsController(session);
    addTearDown(controller.dispose);
    await controller.load();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LivestreamsPage(session: session, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(Key('livestream-$livestreamId')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('livestream-review-server')));
    await tester.pumpAndSettle();

    expect(requestLists, 1);
    final TextField field = tester.widget<TextField>(
      find.byKey(const Key('livestream-requests-server-id')),
    );
    expect(field.controller!.text, serverId);
    expect(find.byKey(const Key('livestream-requests-page')), findsOneWidget);
  });
}
