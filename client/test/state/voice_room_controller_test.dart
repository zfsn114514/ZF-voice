/// 语音房间控制器测试：状态机、失败分类、成员归约与麦克风控制。
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/voice_room_controller.dart';

import '../features/voice/voice_test_support.dart';
import 'controller_test_support.dart';

const String kChannelId = '019a0000-0000-7000-8000-000000000004';

void main() {
  group('VoiceRoomController', () {
    late FakeVoiceGateway gateway;
    late List<ApiHttpRequest> requests;

    Future<AppSessionController> buildSession({
      int joinStatus = 200,
      int tokenStatus = 200,
      Map<String, Object?>? tokenBody,
    }) {
      requests = <ApiHttpRequest>[];
      return loggedInController(
        onSend: (ApiHttpRequest request) {
          requests.add(request);
          if (request.uri.path.endsWith('/livekit-token')) {
            if (tokenStatus != 200) {
              return errorResponse('forbidden', '拒绝签发', statusCode: tokenStatus);
            }
            return jsonResponse(tokenBody ?? loadExampleJson('livekitToken'));
          }
          if (joinStatus != 200) {
            return errorResponse(
              joinStatus == 401 ? 'unauthorized' : 'forbidden',
              '拒绝加入',
              statusCode: joinStatus,
            );
          }
          return jsonResponse(loadExampleJson('channelJoin'));
        },
      );
    }

    VoiceRoomController build(AppSessionController session) {
      final VoiceRoomController controller = VoiceRoomController(
        session: session,
        gateway: gateway,
      );
      addTearDown(controller.dispose);
      return controller;
    }

    setUp(() {
      gateway = FakeVoiceGateway();
    });

    test('加入成功：先申请许可再签发 Token，阶段依次推进', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      final List<VoiceConnectionPhase> phases = <VoiceConnectionPhase>[];
      controller.addListener(() {
        if (phases.isEmpty || phases.last != controller.phase) {
          phases.add(controller.phase);
        }
      });

      final bool ok = await controller.join(
        channelId: kChannelId,
        password: 'secret-123',
      );

      expect(ok, isTrue);
      expect(phases, <VoiceConnectionPhase>[
        VoiceConnectionPhase.requestingToken,
        VoiceConnectionPhase.connecting,
        VoiceConnectionPhase.connected,
      ]);
      expect(requests.map((ApiHttpRequest r) => '${r.method} ${r.uri.path}'), <String>[
        'POST /v1/channels/$kChannelId/join',
        'POST /v1/channels/$kChannelId/livekit-token',
      ]);
      expect(decodeJsonBody(requests.first)['channelPassword'], 'secret-123');
      expect(gateway.connects, hasLength(1));
      expect(gateway.connects.single.url, 'wss://voice.example.com');
      expect(gateway.connects.single.token, isNotEmpty);
      expect(controller.participants, hasLength(2));
      expect(controller.participants.first.isLocal, isTrue);
      expect(controller.canPublish, isTrue);
      expect(controller.errorText, isNull);
    });

    test('Token 签发失败：不建立媒体连接，失败分类为权限', () async {
      final AppSessionController session = await buildSession(tokenStatus: 403);
      final VoiceRoomController controller = build(session);

      final bool ok = await controller.join(channelId: kChannelId);

      expect(ok, isFalse);
      expect(controller.phase, VoiceConnectionPhase.failed);
      expect(controller.failureKind, VoiceFailureKind.authorization);
      expect(gateway.connects, isEmpty);
      expect(controller.errorText, isNotNull);
    });

    test('加入许可返回 401：清空会话并要求重新登录', () async {
      final AppSessionController session = await buildSession(joinStatus: 401);
      expect(session.isAuthenticated, isTrue);
      final VoiceRoomController controller = build(session);

      await controller.join(channelId: kChannelId);

      expect(controller.failureKind, VoiceFailureKind.authorization);
      expect(session.isAuthenticated, isFalse);
    });

    test('媒体连接超时：失败可重试，重试重新申请 Token', () async {
      final AppSessionController session = await buildSession();
      gateway.connectError =
          VoiceGatewayFailure(VoiceFailureKind.timeout, '信令连接超时');
      final VoiceRoomController controller = build(session);

      final bool first = await controller.join(channelId: kChannelId);
      expect(first, isFalse);
      expect(controller.failureKind, VoiceFailureKind.timeout);
      expect(controller.phase, VoiceConnectionPhase.failed);
      expect(gateway.connects, hasLength(1));

      gateway.connectError = null;
      final bool second = await controller.retry();

      expect(second, isTrue);
      expect(controller.phase, VoiceConnectionPhase.connected);
      expect(gateway.connects, hasLength(2));
      expect(requests.where((ApiHttpRequest r) => r.uri.path.endsWith('/livekit-token')),
          hasLength(2));
    });

    test('重复的加入事件不会产生重复成员，未知成员的更新不会复活幽灵成员', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);

      gateway.emitJoined(const VoiceParticipant(
        identity: 'remote-1',
        name: '小林',
        isLocal: false,
        isMuted: false,
        isSpeaking: false,
      ));
      await pumpEventQueue();
      expect(controller.participants, hasLength(2));

      gateway.emit(const VoiceParticipantUpdatedEvent(VoiceParticipant(
        identity: 'ghost-9',
        name: '幽灵',
        isLocal: false,
        isMuted: false,
        isSpeaking: false,
      )));
      await pumpEventQueue();
      expect(
        controller.participants.where((VoiceParticipant p) => p.identity == 'ghost-9'),
        isEmpty,
      );
    });

    test('成员离开与说话状态按事件归约', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);

      gateway.emitSpeakers(<String>{'remote-1'});
      await pumpEventQueue();
      expect(
        controller.participants
            .firstWhere((VoiceParticipant p) => p.identity == 'remote-1')
            .isSpeaking,
        isTrue,
      );

      gateway.emitSpeakers(<String>{});
      await pumpEventQueue();
      expect(
        controller.participants
            .firstWhere((VoiceParticipant p) => p.identity == 'remote-1')
            .isSpeaking,
        isFalse,
      );

      gateway.emitLeft('remote-1');
      await pumpEventQueue();
      expect(controller.participants, hasLength(1));
      expect(controller.participants.single.isLocal, isTrue);
    });

    test('重连阶段可区分，恢复后回到已连接', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);

      gateway.emitPhase(VoiceConnectionPhase.reconnecting);
      await pumpEventQueue();
      expect(controller.phase, VoiceConnectionPhase.reconnecting);

      gateway.emitPhase(VoiceConnectionPhase.connected);
      await pumpEventQueue();
      expect(controller.phase, VoiceConnectionPhase.connected);
    });

    test('意外断开进入失败可重试；主动离开回到未连接', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);

      gateway.emitDisconnected(reason: 'network');
      await pumpEventQueue();
      expect(controller.phase, VoiceConnectionPhase.failed);
      expect(controller.failureKind, VoiceFailureKind.signaling);
      expect(controller.errorText, contains('语音连接已断开'));

      gateway.emitPhase(VoiceConnectionPhase.reconnecting);
      await pumpEventQueue();
      expect(controller.phase, VoiceConnectionPhase.failed);

      await controller.join(channelId: kChannelId);
      expect(controller.phase, VoiceConnectionPhase.connected);

      await controller.leave();
      expect(controller.phase, VoiceConnectionPhase.idle);
      expect(controller.participants, isEmpty);
      expect(gateway.disconnectCalls, greaterThanOrEqualTo(1));
    });

    test('Token 不允许发布时拒绝打开麦克风', () async {
      final Map<String, Object?> tokenBody = loadExampleJson('livekitToken')
        ..['canPublish'] = false;
      final AppSessionController session =
          await buildSession(tokenBody: tokenBody);
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      expect(controller.canPublish, isFalse);

      final bool ok = await controller.toggleMicrophone();

      expect(ok, isFalse);
      expect(gateway.micRequests, isEmpty);
      expect(controller.micEnabled, isFalse);
      expect(controller.errorText, contains('不允许发布麦克风'));
    });

    test('麦克风开关成功与失败分别反映到状态与错误文案', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);

      expect(await controller.toggleMicrophone(), isTrue);
      expect(gateway.micRequests, <bool>[true]);
      expect(controller.micEnabled, isTrue);

      gateway.micFails = true;
      expect(await controller.toggleMicrophone(), isFalse);
      expect(controller.micEnabled, isTrue);
      expect(controller.errorText, isNotNull);
    });

    test('进入房间自动枚举设备；设备消失时清理失效选择', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(
        controller.audioInputs.map((VoiceAudioDevice d) => d.id),
        <String>['mic-1', 'mic-2'],
      );
      expect(
        controller.audioOutputs.map((VoiceAudioDevice d) => d.id),
        <String>['spk-1'],
      );
      expect(controller.supportsOutputSelection, isTrue);

      expect(await controller.selectAudioInput('mic-2'), isTrue);
      expect(controller.selectedAudioInputId, 'mic-2');
      expect(gateway.selectedDeviceIds.last, 'mic-2');

      gateway.inputDevices = gateway.inputDevices
          .where((VoiceAudioDevice d) => d.id != 'mic-2')
          .toList();
      await controller.loadAudioDevices();
      expect(controller.selectedAudioInputId, isNull);
      expect(controller.audioInputs, hasLength(1));
    });

    test('平台不支持切换扬声器时拒绝并给出提示', () async {
      gateway.outputSelectionSupported = false;
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(controller.supportsOutputSelection, isFalse);
      expect(await controller.selectAudioOutput('spk-1'), isFalse);
      expect(gateway.selectedDeviceIds, isEmpty);
      expect(controller.errorText, contains('不支持切换扬声器'));
    });

    test('音频处理开关应用到网关并反映状态；失败保留旧设置', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      final VoiceAudioProcessingOptions options = controller.processing
          .copyWith(noiseSuppression: false, highPassFilter: true);
      expect(await controller.setAudioProcessing(options), isTrue);
      expect(controller.processing, options);
      expect(gateway.processingRequests.single, options);

      gateway.processingFails = true;
      final VoiceAudioProcessingOptions next =
          options.copyWith(autoGainControl: false);
      expect(await controller.setAudioProcessing(next), isFalse);
      expect(controller.processing, options);
      expect(controller.errorText, contains('音频处理设置未能应用'));
    });

    test('设备枚举失败给出可展示错误；刷新成功后可恢复', () async {
      gateway.devicesFail = true;
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(controller.audioInputs, isEmpty);
      expect(controller.errorText, contains('无法读取音频设备列表'));

      gateway.devicesFail = false;
      await controller.loadAudioDevices();
      expect(controller.audioInputs, isNotEmpty);
      expect(controller.errorText, isNull);
    });

    test('系统设备热插拔事件触发重新枚举', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      gateway.inputDevices = <VoiceAudioDevice>[
        ...gateway.inputDevices,
        const VoiceAudioDevice(
          id: 'mic-3',
          label: '蓝牙耳机麦克风',
          kind: VoiceAudioDeviceKind.input,
        ),
      ];
      gateway.emitDevicesChanged();
      await pumpEventQueue();

      expect(
        controller.audioInputs.map((VoiceAudioDevice d) => d.id),
        contains('mic-3'),
      );
    });

    test('加入过程中重复点击不会发起第二次连接', () async {
      final AppSessionController session = await buildSession();
      final Completer<void> gate = Completer<void>();
      gateway.connectGate = gate;
      final VoiceRoomController controller = build(session);

      final Future<bool> first = controller.join(channelId: kChannelId);
      await pumpEventQueue();
      expect(controller.phase, VoiceConnectionPhase.connecting);

      final bool second = await controller.join(channelId: kChannelId);
      expect(second, isFalse);

      gate.complete();
      expect(await first, isTrue);
      expect(gateway.connects, hasLength(1));
    });
  });
}