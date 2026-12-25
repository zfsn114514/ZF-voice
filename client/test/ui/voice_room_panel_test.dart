/// 语音面板界面测试：未连接、连接中、已连接、失败与重连提示。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/voice_room_controller.dart';
import 'package:zfvoice_client/ui/widgets/voice_room_panel.dart';

import '../features/voice/voice_test_support.dart';
import '../state/controller_test_support.dart';

const String kChannelId = '019a0000-0000-7000-8000-000000000004';

void main() {
  Future<(VoiceRoomController, FakeVoiceGateway)> pumpPanel(
    WidgetTester tester, {
    Object? connectError,
  }) async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path.endsWith('/livekit-token')) {
          return jsonResponse(loadExampleJson('livekitToken'));
        }
        return jsonResponse(loadExampleJson('channelJoin'));
      },
    );
    final FakeVoiceGateway gateway = FakeVoiceGateway()
      ..connectError = connectError;
    final VoiceRoomController controller = VoiceRoomController(
      session: session,
      gateway: gateway,
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ListenableBuilder(
              listenable: controller,
              builder: (BuildContext context, _) {
                return VoiceRoomPanel(
                  voice: controller,
                  onJoin: () => unawaited(controller.join(
                    channelId: kChannelId,
                    password: 'secret-123',
                  )),
                );
              },
            ),
          ),
        ),
      ),
    );
    return (controller, gateway);
  }

  testWidgets('加入后展示成员与麦克风开关，离开回到未连接', (WidgetTester tester) async {
    final (VoiceRoomController controller, FakeVoiceGateway gateway) =
        await pumpPanel(tester);

    expect(find.text('未连接'), findsOneWidget);
    expect(find.byKey(const Key('voice-join-button')), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-join-button')));
    await tester.pumpAndSettle();

    expect(controller.phase, VoiceConnectionPhase.connected);
    expect(find.text('已连接'), findsOneWidget);
    expect(find.text('2 人在房间'), findsOneWidget);
    expect(find.text('小林'), findsOneWidget);
    expect(find.text('打开麦克风'), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-mic-button')));
    await tester.pumpAndSettle();

    expect(gateway.micRequests, <bool>[true]);
    expect(find.text('关闭麦克风'), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-leave-button')));
    await tester.pumpAndSettle();

    expect(controller.phase, VoiceConnectionPhase.idle);
    expect(find.text('未连接'), findsOneWidget);
    expect(find.byKey(const Key('voice-participant-count')), findsNothing);
  });

  testWidgets('音频设置区可切换设备与处理开关', (WidgetTester tester) async {
    final (VoiceRoomController controller, FakeVoiceGateway gateway) =
        await pumpPanel(tester);

    await tester.tap(find.byKey(const Key('voice-join-button')));
    await tester.pumpAndSettle();

    final Finder settings = find.byKey(const Key('voice-audio-settings'));
    await tester.ensureVisible(settings);
    await tester.tap(settings);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('voice-input-select')), findsOneWidget);
    expect(find.byKey(const Key('voice-output-select')), findsOneWidget);
    expect(find.byKey(const Key('voice-noise-suppression')), findsOneWidget);
    expect(find.byKey(const Key('voice-high-pass')), findsOneWidget);

    await tester.tap(find.byKey(const Key('voice-noise-suppression')));
    await tester.pumpAndSettle();
    expect(controller.processing.noiseSuppression, isFalse);
    expect(gateway.processingRequests.single.noiseSuppression, isFalse);

    await tester.tap(find.byKey(const Key('voice-input-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('USB 麦克风').last);
    await tester.pumpAndSettle();

    expect(gateway.selectedDeviceIds.last, 'mic-2');
    expect(controller.selectedAudioInputId, 'mic-2');
  });

  testWidgets('连接失败展示分类文案与重试入口', (WidgetTester tester) async {
    await pumpPanel(
      tester,
      connectError: VoiceGatewayFailure(VoiceFailureKind.timeout, '信令连接超时'),
    );

    await tester.tap(find.byKey(const Key('voice-join-button')));
    await tester.pumpAndSettle();

    expect(find.text('失败'), findsOneWidget);
    expect(find.byKey(const Key('voice-error')), findsOneWidget);
    expect(find.textContaining('信令连接超时'), findsWidgets);
    expect(find.byKey(const Key('voice-retry-button')), findsOneWidget);
    expect(find.byKey(const Key('voice-cancel-button')), findsOneWidget);
  });

  testWidgets('重连时展示提示条，恢复后消失', (WidgetTester tester) async {
    final (VoiceRoomController controller, FakeVoiceGateway gateway) =
        await pumpPanel(tester);

    await tester.tap(find.byKey(const Key('voice-join-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('voice-reconnecting-banner')), findsNothing);

    gateway.emitPhase(VoiceConnectionPhase.reconnecting);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('voice-reconnecting-banner')), findsOneWidget);
    expect(find.text('重连中'), findsOneWidget);

    gateway.emitPhase(VoiceConnectionPhase.connected);
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('voice-reconnecting-banner')), findsNothing);
    expect(controller.phase, VoiceConnectionPhase.connected);
  });
}