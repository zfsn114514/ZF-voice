/// 语音层测试替身：不加载原生 WebRTC，完全在内存中驱动事件。
library;

import 'dart:async';

import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';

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

  List<VoiceAudioDevice> inputDevices = <VoiceAudioDevice>[
    const VoiceAudioDevice(
      id: 'mic-1',
      label: '内置麦克风',
      kind: VoiceAudioDeviceKind.input,
    ),
    const VoiceAudioDevice(
      id: 'mic-2',
      label: 'USB 麦克风',
      kind: VoiceAudioDeviceKind.input,
    ),
  ];

  List<VoiceAudioDevice> outputDevices = <VoiceAudioDevice>[
    const VoiceAudioDevice(
      id: 'spk-1',
      label: '内置扬声器',
      kind: VoiceAudioDeviceKind.output,
    ),
  ];

  final List<String> selectedDeviceIds = <String>[];
  final List<VoiceAudioProcessingOptions> processingRequests =
      <VoiceAudioProcessingOptions>[];
  final Map<String, double> participantVolumes = <String, double>{};
  final List<String> participantVolumeCalls = <String>[];
  final List<({List<int> payload, String? topic})> sentData =
      <({List<int> payload, String? topic})>[];
  final List<bool> screenShareRequests = <bool>[];
  final List<VoiceScreenShareOptions> screenShareOptions =
      <VoiceScreenShareOptions>[];

  bool outputSelectionSupported = true;
  bool devicesFail = false;
  bool processingFails = false;
  bool participantVolumeFails = false;
  bool sendDataFails = false;
  bool screenShareSupported = true;
  bool screenShareFails = false;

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
  bool get supportsOutputSelection => outputSelectionSupported;

  @override
  bool get supportsScreenShare => screenShareSupported;

  @override
  Future<List<VoiceAudioDevice>> listAudioDevices(
    VoiceAudioDeviceKind kind,
  ) async {
    if (devicesFail) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '无法读取音频设备列表，请检查系统权限',
      );
    }
    return kind == VoiceAudioDeviceKind.input
        ? List<VoiceAudioDevice>.of(inputDevices)
        : List<VoiceAudioDevice>.of(outputDevices);
  }

  @override
  Future<void> selectAudioDevice(VoiceAudioDevice device) async {
    if (device.kind == VoiceAudioDeviceKind.output &&
        !outputSelectionSupported) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '当前平台不支持切换扬声器',
      );
    }
    selectedDeviceIds.add(device.id);
  }

  @override
  Future<void> applyAudioProcessing(
    VoiceAudioProcessingOptions options,
  ) async {
    processingRequests.add(options);
    if (processingFails) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '音频处理设置未能应用，请重试',
      );
    }
  }

  @override
  Future<void> setParticipantVolume(String identity, double volume) async {
    participantVolumes[identity] = volume;
    participantVolumeCalls.add(identity);
    if (participantVolumeFails) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '无法调整该成员的音量，请重试',
      );
    }
  }

  @override
  Future<void> sendData(List<int> payload, {String? topic}) async {
    if (sendDataFails) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.signaling,
        '数据通道发送失败，请重试',
      );
    }
    sentData.add((payload: List<int>.of(payload), topic: topic));
  }

  @override
  Future<void> setScreenShareEnabled(
    bool enabled, {
    VoiceScreenShareOptions options = const VoiceScreenShareOptions(),
  }) async {
    screenShareRequests.add(enabled);
    screenShareOptions.add(options);
    if (screenShareFails) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '屏幕共享未能开始，请检查系统录屏权限',
      );
    }
    emit(VoiceScreenShareChangedEvent(enabled: enabled));
  }

  /// 模拟收到远端数据通道消息。
  void emitData(
    List<int> payload, {
    String? topic,
    String? senderIdentity = 'remote-1',
  }) {
    emit(
      VoiceDataReceivedEvent(
        payload: payload,
        topic: topic,
        senderIdentity: senderIdentity,
      ),
    );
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

  void emitDevicesChanged() {
    emit(const VoiceAudioDevicesChangedEvent());
  }
}

/// 内存设置存储：记录保存次数，便于断言持久化调用。
class MemoryVoiceSettingsStore implements VoiceSettingsStore {
  VoiceSettings? settings;
  int saveCalls = 0;

  @override
  Future<VoiceSettings?> load() async => settings;

  @override
  Future<void> save(VoiceSettings value) async {
    settings = value;
    saveCalls += 1;
  }
}
