/// 登录会话页：分页加载、当前设备标记与撤销其他会话。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/sessions_page.dart';

import '../state/controller_test_support.dart';

const String kCurrentSession = '019a0000-0000-7000-8000-000000000002';
const String kOtherSession = '019a0000-0000-7000-8000-000000000010';
const String kThirdSession = '019a0000-0000-7000-8000-000000000011';

Map<String, Object?> _session(
  String id,
  String device, {
  String? revokedAt,
}) {
  return <String, Object?>{
    'sessionId': id,
    'userId': '019a0000-0000-7000-8000-000000000001',
    'deviceLabel': device,
    'createdAt': '2026-12-25T08:00:00.000000000Z',
    'lastSeenAt': '2026-12-25T08:05:00.000000000Z',
    'expiresAt': '2026-12-26T08:00:00Z',
    'revokedAt': revokedAt,
  };
}

void main() {
  testWidgets('列出会话、标记当前设备、分页加载并撤销其他设备', (
    WidgetTester tester,
  ) async {
    final List<String> deleted = <String>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/auth/sessions' && request.method == 'GET') {
          final String? cursor = request.uri.queryParameters['cursor'];
          if (cursor == null) {
            return jsonResponse(
              pageBody(
                <Object?>[
                  _session(kCurrentSession, 'Windows Desktop'),
                  _session(kOtherSession, 'Pixel 8'),
                ],
                nextCursor: 'cursor-2',
                hasMore: true,
              ),
            );
          }
          return jsonResponse(
            pageBody(<Object?>[_session(kThirdSession, 'iPad')]),
          );
        }
        if (path.startsWith('/v1/auth/sessions/') &&
            request.method == 'DELETE') {
          deleted.add(path.split('/').last);
          return jsonResponse(null, statusCode: 204);
        }
        return errorResponse('not_found', 'unexpected $path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(home: SessionsPage(session: session)),
    );
    await tester.pumpAndSettle();

    expect(find.text('当前设备'), findsOneWidget);
    expect(find.text('Pixel 8'), findsOneWidget);
    expect(
        find.byKey(const Key('session-revoke-$kCurrentSession')), findsNothing);
    expect(
        find.byKey(const Key('session-revoke-$kOtherSession')), findsOneWidget);

    await tester.tap(find.byKey(const Key('sessions-load-more')));
    await tester.pumpAndSettle();
    expect(find.text('iPad'), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const Key('session-revoke-$kThirdSession')),
    );
    await tester.tap(find.byKey(const Key('session-revoke-$kThirdSession')));
    await tester.pumpAndSettle();
    expect(find.text('将撤销「iPad」的登录状态，该设备需要重新登录。'), findsOneWidget);
    await tester.tap(find.byKey(const Key('session-revoke-confirm')));
    await tester.pumpAndSettle();

    expect(deleted, <String>[kThirdSession]);
    expect(find.text('iPad'), findsNothing);
    expect(find.text('已撤销「iPad」的登录会话'), findsOneWidget);

    await tester.tap(find.byKey(const Key('sessions-revoke-others')));
    await tester.pumpAndSettle();
    expect(find.text('将撤销 1 个其他设备的登录状态，这些设备需要重新登录。'), findsOneWidget);
    await tester.tap(find.byKey(const Key('sessions-revoke-others-confirm')));
    await tester.pumpAndSettle();

    expect(deleted, <String>[kThirdSession, kOtherSession]);
    expect(find.text('Pixel 8'), findsNothing);
    expect(find.text('已撤销 1 个其他登录会话'), findsOneWidget);
    expect(find.byKey(const Key('sessions-revoke-others')), findsNothing);
  });
}
