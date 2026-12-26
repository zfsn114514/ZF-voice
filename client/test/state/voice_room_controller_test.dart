/// 语音房间控制器测试：状态机、失败分类、成员归约与麦克风控制。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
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
      int viewerTokenStatus = 200,
      Map<String, Object?>? viewerTokenBody,
    }) {
      requests = <ApiHttpRequest>[];
      return loggedInController(
        onSend: (ApiHttpRequest request) {
          requests.add(request);
          if (request.uri.path.endsWith('/viewer-token')) {
            if (viewerTokenStatus != 200) {
              return errorResponse('forbidden', '拒绝观看',
                  statusCode: viewerTokenStatus);
            }
            return jsonResponse(
                viewerTokenBody ?? loadExampleJson('livekitToken'));
          }
          if (request.uri.path.endsWith('/livekit-token')) {
            if (tokenStatus != 200) {
              return errorResponse('forbidden', '拒绝签发',
                  statusCode: tokenStatus);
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

    VoiceRoomController build(
      AppSessionController session, {
      VoiceSettingsStore? settingsStore,
    }) {
      final VoiceRoomController controller = VoiceRoomController(
        session: session,
        gateway: gateway,
        settingsStore: settingsStore,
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
      expect(
          requests.map((ApiHttpRequest r) => '${r.method} ${r.uri.path}'),
          <String>[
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
      expect(
          requests.where(
              (ApiHttpRequest r) => r.uri.path.endsWith('/livekit-token')),
          hasLength(2));
    });

    test('观看直播只申请 viewer-token，观众不能发布麦克风', () async {
      final Map<String, Object?> viewerToken =
          Map<String, Object?>.from(loadExampleJson('livekitToken'))
            ..['canPublish'] = false;
      final AppSessionController session =
          await buildSession(viewerTokenBody: viewerToken);
      final VoiceRoomController controller = build(session);

      final bool ok = await controller.joinLivestream(
        '019a0000-0000-7000-8000-000000000008',
      );

      expect(ok, isTrue);
      expect(
          requests.map((ApiHttpRequest r) => '${r.method} ${r.uri.path}'),
          <String>[
            'POST /v1/livestreams/019a0000-0000-7000-8000-000000000008'
                '/viewer-token',
          ],
          reason: '观众不加入频道，也不签发频道 Token');
      expect(controller.canPublish, isFalse);
      expect(controller.activeLivestreamId,
          '019a0000-0000-7000-8000-000000000008');

      final bool micOk = await controller.toggleMicrophone();
      expect(micOk, isFalse);
      expect(controller.errorText, contains('不允许发布麦克风'));
      expect(gateway.micRequests, isEmpty);
    });

    test('远端摄像头事件写入 remoteCameras，取消后移除', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);

      final Object track = Object();
      gateway.emit(VoiceRemoteCameraEvent(
        identity: 'remote-1',
        enabled: true,
        track: track,
      ));
      await pumpEventQueue();
      expect(controller.remoteCameras['remote-1'], same(track));

      gateway.emit(const VoiceRemoteCameraEvent(
        identity: 'remote-1',
        enabled: false,
      ));
      await pumpEventQueue();
      expect(controller.remoteCameras, isEmpty);
    });

    test('观看连接失败后可重试并重新申请 viewer-token', () async {
      final AppSessionController session = await buildSession();
      gateway.connectError =
          VoiceGatewayFailure(VoiceFailureKind.signaling, '连接被拒绝');
      final VoiceRoomController controller = build(session);

      final bool first = await controller.joinLivestream(
        '019a0000-0000-7000-8000-000000000008',
      );
      expect(first, isFalse);
      expect(controller.phase, VoiceConnectionPhase.failed);

      gateway.connectError = null;
      final bool second = await controller.retry();

      expect(second, isTrue);
      expect(
          requests.where((ApiHttpRequest r) =>
              r.uri.path.endsWith('/viewer-token')),
          hasLength(2));
      expect(
          requests.where((ApiHttpRequest r) => r.uri.path.endsWith('/join')),
          isEmpty);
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
        controller.participants
            .where((VoiceParticipant p) => p.identity == 'ghost-9'),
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

    test('恢复持久化设置并在进房后应用设备与处理选项', () async {
      final MemoryVoiceSettingsStore store = MemoryVoiceSettingsStore()
        ..settings = VoiceSettings(
          processing: VoiceAudioProcessingOptions(
            noiseSuppression: false,
            highPassFilter: true,
          ),
          inputDeviceId: 'mic-2',
          outputDeviceId: 'spk-1',
          pttEnabled: true,
          pttKeyId: LogicalKeyboardKey.f8.keyId,
          pttKeyLabel: 'F8',
          soundsEnabled: false,
        );
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller =
          build(session, settingsStore: store);

      await controller.settingsReady;
      expect(controller.processing.noiseSuppression, isFalse);
      expect(controller.pttEnabled, isTrue);
      expect(controller.pttKey, LogicalKeyboardKey.f8);
      expect(controller.soundsEnabled, isFalse);

      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(controller.selectedAudioInputId, 'mic-2');
      expect(controller.selectedAudioOutputId, 'spk-1');
      expect(
          gateway.selectedDeviceIds, containsAll(<String>['mic-2', 'spk-1']));
      expect(gateway.processingRequests, isNotEmpty);
      expect(gateway.processingRequests.last.noiseSuppression, isFalse);
      expect(gateway.processingRequests.last.highPassFilter, isTrue);
    });

    test('PTT 按下开启麦克风，松开恢复静音', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      await controller.setPttEnabled(true);
      expect(controller.pttKey, LogicalKeyboardKey.f8);

      expect(
        controller.handlePttKey(LogicalKeyboardKey.f8, pressed: true),
        isTrue,
      );
      await pumpEventQueue();
      expect(controller.pttHeld, isTrue);
      expect(controller.micEnabled, isTrue);
      expect(gateway.micRequests, contains(true));

      expect(
        controller.handlePttKey(LogicalKeyboardKey.f8, pressed: false),
        isTrue,
      );
      await pumpEventQueue();
      expect(controller.pttHeld, isFalse);
      expect(controller.micEnabled, isFalse);
      expect(gateway.micRequests.last, isFalse);
    });

    test('手动开启的麦克风不会被 PTT 松开关闭', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(await controller.toggleMicrophone(), isTrue);
      await controller.setPttEnabled(true);

      controller.handlePttKey(LogicalKeyboardKey.f8, pressed: true);
      await pumpEventQueue();
      controller.handlePttKey(LogicalKeyboardKey.f8, pressed: false);
      await pumpEventQueue();

      expect(controller.micEnabled, isTrue);
      expect(gateway.micRequests, isNot(contains(false)));
    });

    test('PTT 未启用时不消费按键；修饰键不能绑定', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(
        controller.handlePttKey(LogicalKeyboardKey.f8, pressed: true),
        isFalse,
      );
      expect(gateway.micRequests, isEmpty);

      expect(
        await controller.setPttKey(LogicalKeyboardKey.shiftLeft),
        isFalse,
      );
      expect(controller.pttKey, isNull);
    });

    test('音频设置与 PTT 变更写入设置存储', () async {
      final MemoryVoiceSettingsStore store = MemoryVoiceSettingsStore();
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller =
          build(session, settingsStore: store);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      await controller.setAudioProcessing(
        const VoiceAudioProcessingOptions(noiseSuppression: false),
      );
      await controller.selectAudioInput('mic-2');
      await controller.setPttEnabled(true);
      await controller.setSoundsEnabled(false);

      expect(store.settings, isNotNull);
      expect(store.settings!.processing.noiseSuppression, isFalse);
      expect(store.settings!.inputDeviceId, 'mic-2');
      expect(store.settings!.pttEnabled, isTrue);
      expect(store.settings!.pttKey, LogicalKeyboardKey.f8);
      expect(store.settings!.soundsEnabled, isFalse);
      expect(store.saveCalls, greaterThan(0));
    });

    test('发送聊天刷新信号，并只接受同频道同 topic 的信号', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      expect(await controller.announceChatUpdate('msg-1'), isFalse);

      await controller.join(channelId: kChannelId);
      await pumpEventQueue();
      final List<void> updates = <void>[];
      final StreamSubscription<void> subscription =
          controller.chatUpdates.listen(updates.add);

      expect(await controller.announceChatUpdate('msg-1'), isTrue);
      final Map<String, Object?> sent = (jsonDecode(
        utf8.decode(gateway.sentData.single.payload),
      ) as Map)
          .cast<String, Object?>();
      expect(sent['type'], 'chat.updated');
      expect(sent['channelId'], kChannelId);
      expect(sent['messageId'], 'msg-1');
      expect(
          gateway.sentData.single.topic, VoiceRoomController.chatSignalTopic);

      void emit({String channel = kChannelId, String topic = 'zfvoice.chat'}) {
        gateway.emitData(
          utf8.encode(
            jsonEncode(<String, Object?>{
              'v': 1,
              'type': 'chat.updated',
              'channelId': channel,
              'messageId': 'msg-2',
            }),
          ),
          topic: topic,
        );
      }

      emit(channel: '019a0000-0000-7000-8000-000000000099');
      emit(topic: 'other');
      await pumpEventQueue();
      expect(updates, isEmpty);

      emit();
      await pumpEventQueue();
      expect(updates, hasLength(1));

      gateway.sendDataFails = true;
      expect(await controller.announceChatUpdate('msg-3'), isFalse);
      await subscription.cancel();
    });

    test('重连恢复后主动触发一次聊天补拉', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();
      final List<void> updates = <void>[];
      final StreamSubscription<void> subscription =
          controller.chatUpdates.listen(updates.add);

      gateway.emit(const VoiceTransportPhaseChangedEvent(
        VoiceConnectionPhase.reconnecting,
      ));
      await pumpEventQueue();
      expect(updates, isEmpty);

      gateway.emit(const VoiceTransportPhaseChangedEvent(
        VoiceConnectionPhase.connected,
      ));
      await pumpEventQueue();
      expect(updates, hasLength(1));

      gateway.emit(const VoiceTransportPhaseChangedEvent(
        VoiceConnectionPhase.connected,
      ));
      await pumpEventQueue();
      expect(updates, hasLength(1));
      await subscription.cancel();
    });

    test('成员音量可调整、限制在 0–2 并写入设置存储', () async {
      final MemoryVoiceSettingsStore store = MemoryVoiceSettingsStore();
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller =
          build(session, settingsStore: store);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(controller.participantVolume('remote-1'), 1.0);
      expect(await controller.setParticipantVolume('remote-1', 0.35), isTrue);
      expect(controller.participantVolume('remote-1'), 0.35);
      expect(gateway.participantVolumes['remote-1'], 0.35);

      expect(await controller.setParticipantVolume('remote-1', 5), isTrue);
      expect(controller.participantVolume('remote-1'), 2.0);
      expect(gateway.participantVolumes['remote-1'], 2.0);
      expect(store.settings!.participantVolumes['remote-1'], 2.0);

      // 本地成员没有可调音量；未连接时也不接受修改。
      expect(await controller.setParticipantVolume('local-1', 0.5), isFalse);
      await controller.leave();
      expect(await controller.setParticipantVolume('remote-1', 0.5), isFalse);
    });

    test('音量应用失败保留旧值并展示错误', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      gateway.participantVolumeFails = true;
      expect(await controller.setParticipantVolume('remote-1', 0.2), isFalse);
      expect(controller.participantVolume('remote-1'), 1.0);
      expect(controller.errorText, isNotNull);
    });

    test('进房后恢复已保存的成员音量', () async {
      final MemoryVoiceSettingsStore store = MemoryVoiceSettingsStore()
        ..settings = const VoiceSettings(
          participantVolumes: <String, double>{'remote-1': 0.4},
        );
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller =
          build(session, settingsStore: store);

      await controller.settingsReady;
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(controller.participantVolume('remote-1'), 0.4);
      expect(gateway.participantVolumes['remote-1'], 0.4);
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

    test('屏幕共享画质可持久化，共享时使用所选档位并锁定', () async {
      final MemoryVoiceSettingsStore store = MemoryVoiceSettingsStore();
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller =
          build(session, settingsStore: store);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(
          await controller.setScreenShareQuality(
            VoiceScreenShareQuality.p720,
          ),
          isTrue);
      expect(store.settings!.screenShareQuality, VoiceScreenShareQuality.p720);

      expect(await controller.setScreenShareEnabled(true), isTrue);
      expect(gateway.screenShareOptions.single.width, 1280);
      expect(gateway.screenShareOptions.single.height, 720);
      expect(gateway.screenShareOptions.single.maxBitrate, 2500000);

      expect(
          await controller.setScreenShareQuality(
            VoiceScreenShareQuality.p480,
          ),
          isFalse);
      expect(controller.screenShareQuality, VoiceScreenShareQuality.p720);
      expect(controller.errorText, contains('停止共享后'));
    });

    test('开始与停止屏幕共享同步状态', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(await controller.setScreenShareEnabled(true), isTrue);
      expect(controller.screenSharing, isTrue);
      expect(gateway.screenShareRequests, <bool>[true]);

      expect(await controller.setScreenShareEnabled(false), isTrue);
      expect(controller.screenSharing, isFalse);
      expect(gateway.screenShareRequests, <bool>[true, false]);
    });

    test('平台不支持时拒绝屏幕共享并提示', () async {
      gateway.screenShareSupported = false;
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(await controller.setScreenShareEnabled(true), isFalse);
      expect(controller.screenSharing, isFalse);
      expect(controller.errorText, contains('桌面端'));
      expect(gateway.screenShareRequests, isEmpty);
    });

    test('屏幕共享失败保留状态并展示错误', () async {
      gateway.screenShareFails = true;
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      expect(await controller.setScreenShareEnabled(true), isFalse);
      expect(controller.screenSharing, isFalse);
      expect(controller.screenShareBusy, isFalse);
      expect(controller.errorText, isNotNull);
    });

    test('远端共享事件增删轨道，成员离开时清理', () async {
      final AppSessionController session = await buildSession();
      final VoiceRoomController controller = build(session);
      await controller.join(channelId: kChannelId);
      await pumpEventQueue();

      final Object track = Object();
      gateway.emit(
        VoiceRemoteScreenShareEvent(
          identity: 'remote-1',
          enabled: true,
          track: track,
        ),
      );
      await pumpEventQueue();
      expect(controller.remoteScreenShares['remote-1'], same(track));

      gateway.emit(
        const VoiceRemoteScreenShareEvent(
          identity: 'remote-1',
          enabled: false,
        ),
      );
      await pumpEventQueue();
      expect(controller.remoteScreenShares, isEmpty);

      gateway.emit(
        VoiceRemoteScreenShareEvent(
          identity: 'remote-1',
          enabled: true,
          track: track,
        ),
      );
      await pumpEventQueue();
      gateway.emit(
        const VoiceParticipantLeftEvent('remote-1'),
      );
      await pumpEventQueue();
      expect(controller.remoteScreenShares, isEmpty);
    });
  });
}
