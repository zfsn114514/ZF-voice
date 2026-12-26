/// LiveKit 传输实现：把官方 SDK 的房间事件归约为 [VoiceGatewayEvent]。
///
/// - 只做事件/状态映射，不做业务鉴权（权限完全由控制平面签名 Token 决定）；
/// - Token 不写日志，错误信息统一经 [VoiceGatewayFailure] 脱敏；
/// - 不使用 TURN：ICE 服务器由 LiveKit 服务端在 JoinResponse 中下发（v1 仅 STUN）。
library;

import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' as lk;

import 'package:zfvoice_client/features/voice/voice_failure_mapping.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';

class LiveKitVoiceGateway implements VoiceRoomGateway {
  LiveKitVoiceGateway({lk.Room Function()? roomFactory})
      : _roomFactory = roomFactory ?? _defaultRoom;

  static lk.Room _defaultRoom() => lk.Room(
        roomOptions: const lk.RoomOptions(
          adaptiveStream: false,
          dynacast: false,
        ),
      );

  final lk.Room Function() _roomFactory;

  final StreamController<VoiceGatewayEvent> _events =
      StreamController<VoiceGatewayEvent>.broadcast();

  lk.Room? _room;
  lk.EventsListener<lk.RoomEvent>? _listener;

  /// 仅在连接期间为 true：主动断开或连接失败后不再向外推送残留事件。
  bool _active = false;
  bool _disposed = false;

  /// 当前采集选项；设备与处理开关变化时更新，下次发布或重启轨道时生效。
  lk.AudioCaptureOptions _captureOptions = const lk.AudioCaptureOptions();

  /// 已有采集轨道时，处理选项需要重启轨道才能应用。
  bool _captureOptionsDirty = false;

  StreamSubscription<List<lk.MediaDevice>>? _deviceSubscription;

  /// 远端成员音量偏好；成员重新发布轨道时继续应用。
  final Map<String, double> _participantVolumes = <String, double>{};

  @override
  Stream<VoiceGatewayEvent> get events => _events.stream;

  @override
  Future<void> connect(VoiceGatewayConnectRequest request) async {
    if (_disposed) {
      throw VoiceGatewayFailure(VoiceFailureKind.internal, '语音网关已释放，无法连接');
    }
    final Uri? uri = Uri.tryParse(request.url);
    if (uri == null ||
        (uri.scheme != 'wss' && uri.scheme != 'ws') ||
        uri.host.isEmpty) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.discovery,
        '语音服务器地址无效，需要 wss:// 地址',
      );
    }
    await _teardown();

    final lk.Room room = _roomFactory();
    _room = room;
    _active = true;
    _listener = room.createListener();
    _bindEvents(room);

    try {
      await room.connect(
        request.url,
        request.token,
        connectOptions: const lk.ConnectOptions(autoSubscribe: true),
      );
    } catch (error) {
      _active = false;
      await _teardown();
      throw VoiceGatewayFailure(
        classifyConnectFailure(error),
        describeVoiceFailure(error),
      );
    }

    if (room.connectionState != lk.ConnectionState.connected) {
      _active = false;
      await _teardown();
      throw VoiceGatewayFailure(
        VoiceFailureKind.signaling,
        '信令连接未完成，请稍后重试',
      );
    }
  }

  @override
  Future<void> disconnect() async {
    _active = false;
    final lk.Room? room = _room;
    if (room != null) {
      try {
        await room.disconnect();
      } catch (_) {
        // 断开阶段的异常不影响调用方：资源统一在 _teardown 中释放。
      }
    }
    await _teardown();
  }

  @override
  Future<void> setMicrophoneEnabled(bool enabled) async {
    final lk.LocalParticipant? local = _room?.localParticipant;
    if (local == null) {
      throw VoiceGatewayFailure(VoiceFailureKind.internal, '尚未加入语音房间');
    }
    final bool hadTrack = _localAudioTrack != null;
    try {
      await local.setMicrophoneEnabled(
        enabled,
        audioCaptureOptions: _captureOptions,
      );
      if (enabled && hadTrack && _captureOptionsDirty) {
        // 已存在的采集轨道不会因传入新选项而重建；显式重启以应用设备/处理设置。
        await _localAudioTrack?.restartTrack(_captureOptions);
        _captureOptionsDirty = false;
      }
    } catch (_) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        enabled ? '无法打开麦克风，请检查系统权限与设备' : '无法关闭麦克风，请重试',
      );
    }
  }

  @override
  bool get supportsOutputSelection => lk.lkPlatformIsDesktop();

  @override
  bool get supportsScreenShare => lk.lkPlatformIsDesktop();

  @override
  Future<List<VoiceAudioDevice>> listAudioDevices(
    VoiceAudioDeviceKind kind,
  ) async {
    _listenDeviceChanges();
    try {
      final List<lk.MediaDevice> devices = kind == VoiceAudioDeviceKind.input
          ? await lk.Hardware.instance.audioInputs()
          : await lk.Hardware.instance.audioOutputs();
      return <VoiceAudioDevice>[
        for (final lk.MediaDevice device in devices)
          VoiceAudioDevice(
            id: device.deviceId,
            label: device.label,
            kind: kind,
          ),
      ];
    } catch (_) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '无法读取音频设备列表，请检查系统权限',
      );
    }
  }

  @override
  Future<void> selectAudioDevice(VoiceAudioDevice device) async {
    _listenDeviceChanges();
    try {
      if (device.kind == VoiceAudioDeviceKind.output) {
        if (!supportsOutputSelection) {
          throw VoiceGatewayFailure(
            VoiceFailureKind.media,
            '当前平台不支持切换扬声器',
          );
        }
        final lk.MediaDevice? output = await _findDevice(
          device.id,
          isInput: false,
        );
        if (output == null) {
          throw VoiceGatewayFailure(
            VoiceFailureKind.media,
            '所选扬声器已不可用，请刷新设备列表',
          );
        }
        await lk.Hardware.instance.selectAudioOutput(output);
        return;
      }

      final lk.MediaDevice? input = await _findDevice(
        device.id,
        isInput: true,
      );
      if (input == null) {
        throw VoiceGatewayFailure(
          VoiceFailureKind.media,
          '所选麦克风已不可用，请刷新设备列表',
        );
      }
      await lk.Hardware.instance.selectAudioInput(input);
      _captureOptions = _captureOptions.copyWith(deviceId: device.id);
      final lk.LocalAudioTrack? track = _localAudioTrack;
      if (track != null) {
        _captureOptionsDirty = true;
        await track.setDeviceId(device.id);
        // 静音轨道不会立即重启，保留 dirty，等下次开启麦克风后再应用设备。
        if (!track.muted) {
          _captureOptionsDirty = false;
        }
      }
    } on VoiceGatewayFailure {
      rethrow;
    } catch (_) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '切换音频设备失败，请重试',
      );
    }
  }

  @override
  Future<void> applyAudioProcessing(
    VoiceAudioProcessingOptions options,
  ) async {
    _captureOptions = lk.AudioCaptureOptions(
      deviceId: _captureOptions.deviceId,
      noiseSuppression: options.noiseSuppression,
      echoCancellation: options.echoCancellation,
      autoGainControl: options.autoGainControl,
      highPassFilter: options.highPassFilter,
    );
    final lk.LocalAudioTrack? track = _localAudioTrack;
    if (track == null) {
      return;
    }
    if (track.muted) {
      // 麦克风关闭时只记录设置，下次开启并重启轨道后生效。
      _captureOptionsDirty = true;
      return;
    }
    try {
      await track.restartTrack(_captureOptions);
      _captureOptionsDirty = false;
    } catch (_) {
      _captureOptionsDirty = true;
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '音频处理设置未能应用，请重试',
      );
    }
  }

  @override
  Future<void> setParticipantVolume(String identity, double volume) async {
    final double clamped = volume.clamp(0.0, 2.0).toDouble();
    _participantVolumes[identity] = clamped;
    final lk.RemoteParticipant? participant =
        _room?.remoteParticipants[identity];
    if (participant == null) {
      // 成员可能已离开；音量偏好保留，等其重新加入时应用。
      return;
    }
    bool sawTrack = false;
    bool applied = false;
    for (final lk.RemoteTrackPublication<lk.RemoteAudioTrack> publication
        in participant.audioTrackPublications) {
      final lk.RemoteAudioTrack? track = publication.track;
      if (track == null) {
        continue;
      }
      sawTrack = true;
      try {
        await rtc.Helper.setVolume(clamped, track.mediaStreamTrack);
        applied = true;
      } catch (_) {
        // 单条轨道失败不应丢弃其他轨道的音量设置。
      }
    }
    if (sawTrack && !applied) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '无法调整该成员的音量，请重试',
      );
    }
  }

  @override
  Future<void> sendData(List<int> payload, {String? topic}) async {
    final lk.LocalParticipant? local = _room?.localParticipant;
    if (local == null) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.signaling,
        '尚未连接到语音房间，无法发送消息',
      );
    }
    try {
      await local.publishData(payload, reliable: true, topic: topic);
    } catch (_) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.signaling,
        '数据通道发送失败，请重试',
      );
    }
  }

  @override
  Future<void> setScreenShareEnabled(
    bool enabled, {
    VoiceScreenShareOptions options = const VoiceScreenShareOptions(),
  }) async {
    if (!supportsScreenShare) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        '当前平台暂不支持屏幕共享，请使用桌面端',
      );
    }
    final lk.LocalParticipant? local = _room?.localParticipant;
    if (local == null) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.signaling,
        '尚未连接到语音房间，无法共享屏幕',
      );
    }
    try {
      if (enabled) {
        final lk.LocalTrackPublication? publication =
            await local.setScreenShareEnabled(
          true,
          screenShareCaptureOptions: lk.ScreenShareCaptureOptions(
            maxFrameRate: options.maxFrameRate.toDouble(),
            params: lk.VideoParameters(
              dimensions: lk.VideoDimensions(options.width, options.height),
              encoding: lk.VideoEncoding(
                maxFramerate: options.maxFrameRate,
                maxBitrate: options.maxBitrate,
              ),
            ),
          ),
        );
        _emit(
          VoiceScreenShareChangedEvent(
            enabled: publication?.track != null,
            track: publication?.track,
          ),
        );
      } else {
        await local.setScreenShareEnabled(false);
        _emit(const VoiceScreenShareChangedEvent(enabled: false));
      }
    } catch (_) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        enabled ? '屏幕共享未能开始，请检查系统录屏权限' : '屏幕共享未能停止，请重试',
      );
    }
  }

  lk.LocalAudioTrack? get _localAudioTrack {
    final List<lk.LocalTrackPublication<lk.LocalAudioTrack>>? publications =
        _room?.localParticipant?.audioTrackPublications;
    if (publications == null || publications.isEmpty) {
      return null;
    }
    for (final lk.LocalTrackPublication<lk.LocalAudioTrack> publication
        in publications) {
      if (publication.source == lk.TrackSource.microphone) {
        return publication.track;
      }
    }
    return publications.first.track;
  }

  Future<lk.MediaDevice?> _findDevice(
    String id, {
    required bool isInput,
  }) async {
    final List<lk.MediaDevice> devices = isInput
        ? await lk.Hardware.instance.audioInputs()
        : await lk.Hardware.instance.audioOutputs();
    for (final lk.MediaDevice device in devices) {
      if (device.deviceId == id) {
        return device;
      }
    }
    return null;
  }

  void _listenDeviceChanges() {
    if (_deviceSubscription != null || _disposed) {
      return;
    }
    _deviceSubscription =
        lk.Hardware.instance.onDeviceChange.stream.listen((_) {
      _emit(const VoiceAudioDevicesChangedEvent());
    });
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _active = false;
    await _deviceSubscription?.cancel();
    _deviceSubscription = null;
    await _teardown();
    await _events.close();
  }

  void _bindEvents(lk.Room room) {
    final lk.EventsListener<lk.RoomEvent>? listener = _listener;
    if (listener == null) {
      return;
    }
    listener.on<lk.RoomConnectedEvent>((lk.RoomConnectedEvent event) {
      _emitConnected(event.room);
    });
    listener.on<lk.RoomReconnectingEvent>((lk.RoomReconnectingEvent event) {
      _emit(const VoiceTransportPhaseChangedEvent(
        VoiceConnectionPhase.reconnecting,
      ));
    });
    listener.on<lk.RoomReconnectedEvent>((lk.RoomReconnectedEvent event) {
      _emit(const VoiceTransportPhaseChangedEvent(
        VoiceConnectionPhase.connected,
      ));
      // 重连后以服务端快照为准，避免本地残留已离开的成员。
      _emitConnected(room);
    });
    listener.on<lk.RoomDisconnectedEvent>((lk.RoomDisconnectedEvent event) {
      if (!_active) {
        return;
      }
      _active = false;
      _emit(VoiceTransportDisconnectedEvent(reason: event.reason?.name));
    });
    listener.on<lk.ParticipantConnectedEvent>(
      (lk.ParticipantConnectedEvent event) {
        _emit(VoiceParticipantJoinedEvent(_toParticipant(event.participant)));
      },
    );
    listener.on<lk.ParticipantDisconnectedEvent>(
      (lk.ParticipantDisconnectedEvent event) {
        _emit(VoiceParticipantLeftEvent(event.participant.identity));
      },
    );
    listener.on<lk.ParticipantConnectionQualityUpdatedEvent>(
      (lk.ParticipantConnectionQualityUpdatedEvent event) {
        _emit(VoiceParticipantUpdatedEvent(_toParticipant(event.participant)));
      },
    );
    listener.on<lk.ParticipantNameUpdatedEvent>(
      (lk.ParticipantNameUpdatedEvent event) {
        _emit(VoiceParticipantUpdatedEvent(_toParticipant(event.participant)));
      },
    );
    listener.on<lk.TrackMutedEvent>((lk.TrackMutedEvent event) {
      if (event.publication.kind != lk.TrackType.AUDIO) {
        return;
      }
      _emit(VoiceParticipantUpdatedEvent(_toParticipant(event.participant)));
    });
    listener.on<lk.TrackUnmutedEvent>((lk.TrackUnmutedEvent event) {
      if (event.publication.kind != lk.TrackType.AUDIO) {
        return;
      }
      _emit(VoiceParticipantUpdatedEvent(_toParticipant(event.participant)));
    });
    listener.on<lk.TrackSubscribedEvent>((lk.TrackSubscribedEvent event) {
      final lk.Track track = event.track;
      if (track is lk.RemoteVideoTrack &&
          event.publication.source == lk.TrackSource.screenShareVideo) {
        _emit(
          VoiceRemoteScreenShareEvent(
            identity: event.participant.identity,
            enabled: true,
            track: track,
          ),
        );
        return;
      }
      if (track is lk.RemoteVideoTrack) {
        // 摄像头画面：直播观看（viewer-only）据此渲染广播方视频。
        _emit(
          VoiceRemoteCameraEvent(
            identity: event.participant.identity,
            enabled: true,
            track: track,
          ),
        );
        return;
      }
      if (track is! lk.RemoteAudioTrack) {
        return;
      }
      final double? volume = _participantVolumes[event.participant.identity];
      if (volume == null) {
        return;
      }
      unawaited(
        rtc.Helper.setVolume(volume, track.mediaStreamTrack).catchError(
          (Object _) {
            // 轨道已结束时忽略；用户可再次调整音量。
          },
        ),
      );
    });
    listener.on<lk.TrackUnsubscribedEvent>((lk.TrackUnsubscribedEvent event) {
      if (event.publication.source == lk.TrackSource.screenShareVideo) {
        _emit(
          VoiceRemoteScreenShareEvent(
            identity: event.participant.identity,
            enabled: false,
          ),
        );
        return;
      }
      _emit(
        VoiceRemoteCameraEvent(
          identity: event.participant.identity,
          enabled: false,
        ),
      );
    });
    listener.on<lk.DataReceivedEvent>((lk.DataReceivedEvent event) {
      _emit(
        VoiceDataReceivedEvent(
          payload: event.data,
          topic: event.topic,
          senderIdentity: event.participant?.identity,
        ),
      );
    });
    listener.on<lk.ActiveSpeakersChangedEvent>(
      (lk.ActiveSpeakersChangedEvent event) {
        _emit(VoiceActiveSpeakersChangedEvent(
          <String>{for (final lk.Participant p in event.speakers) p.identity},
        ));
      },
    );
  }

  void _emitConnected(lk.Room room) {
    final lk.LocalParticipant? local = room.localParticipant;
    if (local == null) {
      return;
    }
    final List<VoiceParticipant> participants = <VoiceParticipant>[
      _toParticipant(local),
      for (final lk.RemoteParticipant remote in room.remoteParticipants.values)
        _toParticipant(remote),
    ];
    _emit(VoiceRoomConnectedEvent(
      localIdentity: local.identity,
      participants: participants,
    ));
  }

  VoiceParticipant _toParticipant(lk.Participant participant) {
    return VoiceParticipant(
      identity: participant.identity,
      name: participant.name.isEmpty ? participant.identity : participant.name,
      isLocal: participant is lk.LocalParticipant,
      isMuted: participant.isMuted,
      isSpeaking: participant.isSpeaking,
      quality: _quality(participant.connectionQuality),
      audioLevel: participant.audioLevel.clamp(0.0, 1.0),
    );
  }

  static VoiceConnectionQuality _quality(lk.ConnectionQuality quality) {
    return switch (quality) {
      lk.ConnectionQuality.excellent => VoiceConnectionQuality.excellent,
      lk.ConnectionQuality.good => VoiceConnectionQuality.good,
      lk.ConnectionQuality.poor => VoiceConnectionQuality.poor,
      lk.ConnectionQuality.lost => VoiceConnectionQuality.lost,
      lk.ConnectionQuality.unknown => VoiceConnectionQuality.unknown,
    };
  }

  void _emit(VoiceGatewayEvent event) {
    if (_disposed || _events.isClosed) {
      return;
    }
    _events.add(event);
  }

  Future<void> _teardown() async {
    final lk.EventsListener<lk.RoomEvent>? listener = _listener;
    final lk.Room? room = _room;
    _listener = null;
    _room = null;
    if (listener != null) {
      await listener.dispose();
    }
    if (room != null) {
      try {
        await room.dispose();
      } catch (_) {
        // Room 已断开时 dispose 可能抛错，按幂等语义吞掉。
      }
    }
  }
}
