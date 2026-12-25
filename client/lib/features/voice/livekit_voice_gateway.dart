/// LiveKit 传输实现：把官方 SDK 的房间事件归约为 [VoiceGatewayEvent]。
///
/// - 只做事件/状态映射，不做业务鉴权（权限完全由控制平面签名 Token 决定）；
/// - Token 不写日志，错误信息统一经 [VoiceGatewayFailure] 脱敏；
/// - 不使用 TURN：ICE 服务器由 LiveKit 服务端在 JoinResponse 中下发（v1 仅 STUN）。
library;

import 'dart:async';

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
    try {
      await local.setMicrophoneEnabled(enabled);
    } catch (_) {
      throw VoiceGatewayFailure(
        VoiceFailureKind.media,
        enabled ? '无法打开麦克风，请检查系统权限与设备' : '无法关闭麦克风，请重试',
      );
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _active = false;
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