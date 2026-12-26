/// 直播观看页：观众模式连接、错误重试与离开。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/livestreams_controller.dart';
import 'package:zfvoice_client/ui/livestream_watch_page.dart';
import 'package:zfvoice_client/ui/livestreams_page.dart';

import '../features/voice/voice_test_support.dart';
import '../state/controller_test_support.dart';

const String kLivestreamId = '019a0000-0000-7000-8000-000000000008';

Livestream livestreamFromExample() =>
    Livestream.fromJson(loadExampleJson('livestream'));

Future<AppSessionController> sessionWithLiveToken(
  List<ApiHttpRequest> requests, {
  int tokenStatus = 200,
}) {
  return loggedInController(
    onSend: (ApiHttpRequest request) {
      requests.add(request);
      if (request.uri.path.endsWith('/viewer-token')) {
        if (tokenStatus != 200) {
          return errorResponse('forbidden', '不允许观看', statusCode: tokenStatus);
        }
        return jsonResponse(loadExampleJson('livekitToken'));
      }
      if (request.uri.path.endsWith('/heartbeat')) {
        return jsonResponse(loadExampleJson('livestreamHeartbeatResult'));
      }
      return errorResponse('not_found', 'unexpected ${request.uri.path}',
          statusCode: 404);
    },
  );
}

Future<void> revealRetry(WidgetTester tester) async {
  await tester.drag(find.byType(ListView), const Offset(0, -400));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('观众模式进入后展示画面区域与仅订阅说明', (WidgetTester tester) async {
    final FakeVoiceGateway gateway = FakeVoiceGateway();
    final List<ApiHttpRequest> requests = <ApiHttpRequest>[];
    final AppSessionController session = await sessionWithLiveToken(requests);

    await tester.pumpWidget(MaterialApp(
      home: LivestreamWatchPage(
        session: session,
        livestream: livestreamFromExample(),
        voiceGateway: () => gateway,
        heartbeatEnabled: false,
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('livestream-watch-page')), findsOneWidget);
    expect(find.byKey(const Key('livestream-watch-video')), findsOneWidget);
    expect(find.byKey(const Key('livestream-watch-viewer-note')), findsOneWidget);
    expect(
      requests.map((ApiHttpRequest r) => '${r.method} ${r.uri.path}'),
      <String>['POST /v1/livestreams/$kLivestreamId/viewer-token'],
      reason: '观看不加入频道，只申请 viewer-token',
    );
    expect(gateway.connects, hasLength(1));
  });

  testWidgets('申请凭据失败展示错误并可重试', (WidgetTester tester) async {
    final FakeVoiceGateway gateway = FakeVoiceGateway();
    final List<ApiHttpRequest> requests = <ApiHttpRequest>[];
    final AppSessionController session =
        await sessionWithLiveToken(requests, tokenStatus: 403);

    await tester.pumpWidget(MaterialApp(
      home: LivestreamWatchPage(
        session: session,
        livestream: livestreamFromExample(),
        voiceGateway: () => gateway,
        heartbeatEnabled: false,
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('livestream-watch-error')), findsOneWidget);
    await revealRetry(tester);
    expect(find.byKey(const Key('livestream-watch-retry')), findsOneWidget);
    expect(gateway.connects, isEmpty);
  });

  testWidgets('连接失败时可按重试重新订阅', (WidgetTester tester) async {
    final FakeVoiceGateway gateway = FakeVoiceGateway()
      ..connectError = VoiceGatewayFailure(VoiceFailureKind.signaling, '连接被拒绝');
    final List<ApiHttpRequest> requests = <ApiHttpRequest>[];
    final AppSessionController session = await sessionWithLiveToken(requests);

    await tester.pumpWidget(MaterialApp(
      home: LivestreamWatchPage(
        session: session,
        livestream: livestreamFromExample(),
        voiceGateway: () => gateway,
        heartbeatEnabled: false,
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('livestream-watch-error')), findsOneWidget);

    gateway.connectError = null;
    await revealRetry(tester);
    await tester.tap(find.byKey(const Key('livestream-watch-retry')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('livestream-watch-error')), findsNothing);
    expect(gateway.connects, hasLength(2));
    expect(find.byKey(const Key('livestream-watch-viewer-note')), findsOneWidget);
  });

  testWidgets('直播广场可从详情进入观看页', (WidgetTester tester) async {
    final FakeVoiceGateway gateway = FakeVoiceGateway();
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/livestreams') {
          return jsonResponse(
            pageBody(<Object?>[loadExampleJson('livestream')]),
          );
        }
        if (path == '/v1/livestreams/$kLivestreamId' &&
            request.method == 'GET') {
          return jsonResponse(loadExampleJson('livestream'));
        }
        if (path.endsWith('/viewer-token')) {
          return jsonResponse(loadExampleJson('livekitToken'));
        }
        return errorResponse('not_found', 'unexpected $path', statusCode: 404);
      },
    );
    final LivestreamsController controller = LivestreamsController(session);
    addTearDown(controller.dispose);
    await controller.load();

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: LivestreamsPage(
          session: session,
          controller: controller,
          voiceGateway: () => gateway,
          watchHeartbeatEnabled: false,
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(Key('livestream-$kLivestreamId')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('livestream-open-watch')), findsOneWidget);

    await tester.tap(find.byKey(const Key('livestream-open-watch')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('livestream-watch-page')), findsOneWidget);
    expect(find.byKey(const Key('livestream-watch-video')), findsOneWidget);
    expect(gateway.connects, hasLength(1));
  });

  testWidgets('可举报直播且理由必填', (WidgetTester tester) async {
    final FakeVoiceGateway gateway = FakeVoiceGateway();
    final List<Map<String, Object?>> reports = <Map<String, Object?>>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path.endsWith('/viewer-token')) {
          return jsonResponse(loadExampleJson('livekitToken'));
        }
        if (request.uri.path.endsWith('/reports') && request.method == 'POST') {
          reports.add(decodeJsonBody(request));
          return jsonResponse(loadExampleJson('livestreamReport'));
        }
        return errorResponse('not_found', 'unexpected ${request.uri.path}',
            statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(MaterialApp(
      home: LivestreamWatchPage(
        session: session,
        livestream: livestreamFromExample(),
        voiceGateway: () => gateway,
        heartbeatEnabled: false,
      ),
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('livestream-watch-report')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('livestream-report-confirm')));
    await tester.pumpAndSettle();

    expect(find.text('请填写举报理由'), findsOneWidget);
    expect(reports, isEmpty);

    await tester.enterText(
      find.byKey(const Key('livestream-report-reason')),
      '画面含违规内容',
    );
    await tester.tap(find.byKey(const Key('livestream-report-confirm')));
    await tester.pumpAndSettle();

    expect(reports.single['reason'], '画面含违规内容');
    expect(find.text('举报已提交，管理员会尽快处理'), findsOneWidget);
  });
}