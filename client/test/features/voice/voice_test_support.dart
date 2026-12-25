/// 语音层测试替身：不加载原生 WebRTC，完全在内存中驱动事件。
library;

import 'dart:async';

import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';

class FakeVoiceGateway implements VoiceRoomGateway {
  final StreamController<VoiceGatewayEvent> _events =
      StreamController<VoiceGatewayEvent>.broadcast();

  final List<VoiceGatewayConnectRequest> connects =
      <VoiceGatewayConnectRequest>[];
  final List<bool> micRequests = <bool>[];

  int disconnectCalls = 0;
  int disposeCalls = 0;

  /// 非空时 [connect] 抛出该错误。
  Object? connectError;

  /// 为 true 时 [setMicrophoneEnabled] 抛出媒体错误。
  bool micFails = false;

  /// 用于测试“连接中”状态：非空时 connect 挂起。
  Completer<void>? connectGate;

  /// 连接成功时上报的房间快照。
  List<VoiceParticipant> participantsOnConnect = <VoiceParticipant>[
    const VoiceParticipant(
      identity: 'local-1',
      name: '本地用户',
      isLocal: true,
      isMuted: true,
      isSpeaking: false,
    ),
    const VoiceParticipant(
      identity: 'remote-1',
      name: '小林',
      isLocal: false,
      isMuted: false,
      isSpeaking: false,
    ),
  ];

  @override
  Stream<VoiceGatewayEvent> get events => _events.stream;

  @override
  Future<void> connect(VoiceGatewayConnectRequest request) async {
    connects.add(request);
    final Completer<void>? gate = connectGate;
    if (gate != null) {
      await gate.future;
    }
    final Object? failure = connectError;
    if (failure != null) {
      throw failure;
    }
    emit(VoiceRoomConnectedEvent(
      localIdentity: 'local-1',
      participants: participantsOnConnect,
    ));
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls += 1;
  }

  @override
  Future<void> setMicrophoneEnabled(bool enabled) async {
    micRequests.add(enabled);
    if (micFails) {
      throw VoiceGatewayFailure(VoiceFailureKind.media, '无法打开麦克风');
    }
    emit(VoiceParticipantUpdatedEvent(VoiceParticipant(
      identity: 'local-1',
      name: '本地用户',
      isLocal: true,
      isMuted: !enabled,
      isSpeaking: false,
    )));
  }

  @override
  Future<void> dispose() async {
    disposeCalls += 1;
    if (!_events.isClosed) {
      await _events.close();
    }
  }

  void emit(VoiceGatewayEvent event) {
    if (!_events.isClosed) {
      _events.add(event);
    }
  }

  void emitJoined(VoiceParticipant participant) {
    emit(VoiceParticipantJoinedEvent(participant));
  }

  void emitLeft(String identity) {
    emit(VoiceParticipantLeftEvent(identity));
  }

  void emitSpeakers(Set<String> identities) {
    emit(VoiceActiveSpeakersChangedEvent(identities));
  }

  void emitPhase(VoiceConnectionPhase phase) {
    emit(VoiceTransportPhaseChangedEvent(phase));
  }

  void emitDisconnected({String? reason}) {
    emit(VoiceTransportDisconnectedEvent(reason: reason));
  }
}