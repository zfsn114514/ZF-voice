/// 服务器页最近访问区域：打开服务器后出现标签，可清空。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/servers/recent_servers_store.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/servers_controller.dart';
import 'package:zfvoice_client/ui/servers_page.dart';

import '../state/controller_test_support.dart';

const String kServerId = '019a0000-0000-7000-8000-000000000003';

void main() {
  testWidgets('打开服务器后记录最近访问并可清空', (WidgetTester tester) async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers') {
          return jsonResponse(<String, Object?>{
            'items': <Object?>[loadExampleJson('serverSummary')],
            'nextCursor': null,
            'hasMore': false,
          });
        }
        return jsonResponse(<String, Object?>{
          'items': <Object?>[],
          'nextCursor': null,
          'hasMore': false,
        });
      },
    );
    final ServersController controller = ServersController(session);
    await controller.load();
    final RecentServersController recent = RecentServersController(
      InMemoryRecentServersStore(),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ServersPage(
            session: session,
            controller: controller,
            recent: recent,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('recent-server-$kServerId')), findsNothing);

    await tester.tap(find.byKey(const Key('server-$kServerId')));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.text('最近访问'), findsOneWidget);
    expect(find.byKey(const Key('recent-server-$kServerId')), findsOneWidget);

    await tester.tap(find.byKey(const Key('recent-servers-clear')));
    await tester.pumpAndSettle();
    expect(find.text('最近访问'), findsNothing);
    expect(recent.items, isEmpty);
  });
}