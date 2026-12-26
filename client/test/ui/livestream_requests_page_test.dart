/// 开播申请审批页：加载、批准与拒绝。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/livestream_requests_page.dart';

import '../state/controller_test_support.dart';

const String kServerId = '019a0000-0000-7000-8000-000000000003';
const String kRequestId = '019a0000-0000-7000-8000-000000000009';

Map<String, Object?> _requestJson() => loadExampleJson('livestreamRequest');

Map<String, Object?> _decisionJson(String status) {
  final Map<String, Object?> decision = loadExampleJson('livestreamDecision');
  final Map<String, Object?> request =
      Map<String, Object?>.from(decision['request']! as Map)
        ..['status'] = status
        ..['reviewedBy'] = '019a0000-0000-7000-8000-000000000001'
        ..['reviewedAt'] = '2026-12-26T08:00:00.000000000Z';
  decision['request'] = request;
  return decision;
}

void main() {
  testWidgets('批准申请后行状态更新', (WidgetTester tester) async {
    final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/servers/$kServerId/livestream-requests' &&
            request.method == 'GET') {
          return jsonResponse(pageBody(<Object?>[_requestJson()]));
        }
        if (path.endsWith('/decision') && request.method == 'POST') {
          bodies.add(decodeJsonBody(request));
          return jsonResponse(_decisionJson('approved'));
        }
        return errorResponse('not_found', 'unexpected path $path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: LivestreamRequestsPage(
          session: session,
          initialServerId: kServerId,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('livestream-request-$kRequestId')), findsOneWidget);
    expect(
      find.byKey(const Key('livestream-request-approve-$kRequestId')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const Key('livestream-request-approve-$kRequestId')),
    );
    await tester.pumpAndSettle();

    expect(bodies.single['approved'], isTrue);
    expect(find.text('已批准开播申请'), findsOneWidget);
    expect(
      find.byKey(const Key('livestream-request-approve-$kRequestId')),
      findsNothing,
      reason: '已审批的申请不再显示操作按钮',
    );
    expect(find.textContaining('approved'), findsWidgets);
  });

  testWidgets('拒绝申请可填写理由', (WidgetTester tester) async {
    final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/servers/$kServerId/livestream-requests' &&
            request.method == 'GET') {
          return jsonResponse(pageBody(<Object?>[_requestJson()]));
        }
        if (path.endsWith('/decision') && request.method == 'POST') {
          bodies.add(decodeJsonBody(request));
          return jsonResponse(_decisionJson('rejected'));
        }
        return errorResponse('not_found', 'unexpected path $path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: LivestreamRequestsPage(
          session: session,
          initialServerId: kServerId,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const Key('livestream-request-reject-$kRequestId')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('livestream-request-reject-reason')),
      '时段冲突',
    );
    await tester.tap(
      find.byKey(const Key('livestream-request-reject-confirm')),
    );
    await tester.pumpAndSettle();

    expect(bodies.single['approved'], isFalse);
    expect(bodies.single['reason'], '时段冲突');
    expect(find.text('已拒绝开播申请'), findsOneWidget);
  });

  testWidgets('未填写服务器 ID 时提示且不请求', (WidgetTester tester) async {
    int requests = 0;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        requests++;
        return jsonResponse(pageBody(<Object?>[]));
      },
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(home: LivestreamRequestsPage(session: session)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('livestream-requests-load')));
    await tester.pumpAndSettle();

    expect(requests, 0);
    expect(find.text('请输入服务器 ID'), findsOneWidget);
  });
}