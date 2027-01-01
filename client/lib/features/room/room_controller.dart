/// 房间控制器（FR-07 / AC-11~14）：
///
/// 加入许可 → LiveKit 连接 → 房间状态归约；复用语音网关抽象与本地设置持久化。
///
/// 状态机：`idle → requestingToken → connected ⇄ reconnecting`；任一步失败进入
/// `failed`，保留失败分类与可展示文案，支持重试；主动 [leave] 回到 `idle`。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import '../../core/errors.dart';
import '../auth/auth_controller.dart';
import '../chat/chat_controller.dart';
import '../chat/message_cache.dart';
import '../voice/voice_failure_mapping.dart';
import '../voice/voice_gateway.dart';
import '../voice/voice_models.dart';
import '../voice/voice_settings.dart';
import '../voice/voice_sound_player.dart';
import 'local_livekit.dart';
import 'local_room_api.dart';
import 'rejoin_store.dart';
import 'room_api.dart';
import 'voice_gate.dart';

class RoomController extends ChangeNotifier {
  RoomController({
    required AuthController auth,
    required RoomApi roomApi,
    required VoiceRoomGateway gateway,
    VoiceSettingsStore? settingsStore,
    RejoinStore? rejoinStore,
    VoiceSoundPlayer? soundPlayer,
    MessageCache? messageCache,
    LocalRoomApi? localRoomApi,
    Duration connectTimeout = const Duration(seconds: 25),
  }) : _auth = auth,
       _roomApi = roomApi,
       _localRoomApi = localRoomApi,
       _gateway = gateway,
       _settingsStore = settingsStore,
       _rejoinStore = rejoinStore,
       _soundPlayer = soundPlayer,
       _chat = ChatController(cache: messageCache ?? InMemoryMessageCache()),
       _connectTimeout = connectTimeout {
    _subscription = _gateway.events.listen(_onGatewayEvent);
    _soundTracker = VoicePresenceSoundTracker(
      _soundPlayer ?? SilentVoiceSoundPlayer(),
    );
    if (_settingsStore != null) _settingsReady = _restoreSettings();
    if (_rejoinStore != null) _rejoinReady = _restorePreference();
  }

  final AuthController _auth;
  final RoomApi _roomApi;
  final LocalRoomApi? _localRoomApi;
  final VoiceRoomGateway _gateway;
  final VoiceSettingsStore? _settingsStore;
  final RejoinStore? _rejoinStore;
  final VoiceSoundPlayer? _soundPlayer;
  final ChatController _chat;
  final Duration _connectTimeout;

  StreamSubscription<VoiceGatewayEvent>? _subscription;
  late final VoicePresenceSoundTracker _soundTracker;

  VoiceConnectionPhase _phase = VoiceConnectionPhase.idle;
  VoiceFailureKind? _failureKind;
  String? _errorText;
  List<VoiceParticipant> _participants = <VoiceParticipant>[];
  String? _localIdentity;
  String? _activeChannelId;
  String? _activePassword;
  bool _joining = false;
  bool _localDirect = false;
  String? _connectionNotice;

  bool _micEnabled = false;
  bool _micBusy = false;
  bool _deafened = false;
  bool _leaving = false;
  bool _disposed = false;

  List<VoiceAudioDevice> _audioInputs = <VoiceAudioDevice>[];
  List<VoiceAudioDevice> _audioOutputs = <VoiceAudioDevice>[];
  String? _selectedAudioInputId;
  String? _selectedAudioOutputId;

  VoiceAudioProcessingOptions _processing = const VoiceAudioProcessingOptions();
  bool _audioSettingsBusy = false;

  bool _pttEnabled = false;
  LogicalKeyboardKey? _pttKey;
  bool _pttHeld = false;
  bool _pttOpenedMic = false;
  bool _pttMicChanging = false;

  final Map<String, double> _participantVolumes = <String, double>{};
  String? _soloIdentity;
  bool _soundsEnabled = true;

  VoiceActivationMode _mode = VoiceActivationMode.voiceActivation;
  double _noiseGateThreshold = 0.25;
  RejoinPreference _preference = const RejoinPreference();
  bool _preferenceDirty = false;

  bool _screenShareEnabled = false;
  Object? _localShareTrack;
  VoiceScreenShareQuality _shareQuality = VoiceScreenShareQuality.p1080;
  final Map<String, Object?> _remoteShares = <String, Object?>{};

  Future<void> _settingsReady = Future<void>.value();
  Future<void> _rejoinReady = Future<void>.value();

  // ── 只读状态 ──────────────────────────────────────────────────────────

  VoiceConnectionPhase get phase => _phase;
  VoiceFailureKind? get failureKind => _failureKind;
  String? get errorText => _errorText;

  /// 本次进房是否走本机零 Cloudflare 签发链路。
  bool get isLocalDirect => _localDirect;

  /// 本机直连 / 降级状态提示，供房间状态条展示。
  String? get connectionNotice => _connectionNotice;
  List<VoiceParticipant> get participants =>
      List<VoiceParticipant>.unmodifiable(_participants);
  String? get localIdentity => _localIdentity;
  String? get activeChannelId => _activeChannelId;
  bool get isJoining => _joining;
  bool get micEnabled => _micEnabled;
  bool get micBusy => _micBusy;
  bool get deafened => _deafened;
  bool get isInRoom =>
      _phase == VoiceConnectionPhase.connected ||
      _phase == VoiceConnectionPhase.reconnecting;
  bool get supportsOutputSelection => _gateway.supportsOutputSelection;
  List<VoiceAudioDevice> get audioInputs =>
      List<VoiceAudioDevice>.unmodifiable(_audioInputs);
  List<VoiceAudioDevice> get audioOutputs =>
      List<VoiceAudioDevice>.unmodifiable(_audioOutputs);
  String? get selectedAudioInputId => _selectedAudioInputId;
  String? get selectedAudioOutputId => _selectedAudioOutputId;
  VoiceAudioProcessingOptions get processing => _processing;
  bool get audioSettingsBusy => _audioSettingsBusy;
  bool get pttEnabled => _pttEnabled;
  LogicalKeyboardKey? get pttKey => _pttKey;
  bool get pttHeld => _pttHeld;
  bool get soundsEnabled => _soundsEnabled;
  VoiceActivationMode get mode => _mode;
  double get noiseGateThreshold => _noiseGateThreshold;
  RejoinPreference get preference => _preference;

  /// 聊天控制器（DO WebSocket 收发、本地 200 条落盘、未读、成员与管理员操作）。
  ChatController get chat => _chat;

  bool get screenShareEnabled => _screenShareEnabled;
  Object? get localShareTrack => _localShareTrack;
  VoiceScreenShareQuality get shareQuality => _shareQuality;
  bool get supportsScreenShare => _gateway.supportsScreenShare;
  Map<String, Object?> get remoteShares =>
      Map<String, Object?>.unmodifiable(_remoteShares);

  double participantVolume(String identity) =>
      _participantVolumes[identity] ?? 1.0;

  /// 单人放大监听目标；null 表示未开启独占监听。
  String? get soloIdentity => _soloIdentity;
  bool get isSoloListening => _soloIdentity != null;

  /// 本地成员电平（0..1）。
  double get localLevel {
    for (final VoiceParticipant p in _participants) {
      if (p.isLocal) return p.audioLevel;
    }
    return 0;
  }

  // ── 进房 / 挂断 ───────────────────────────────────────────────────────

  /// 加入频道；LiveKit 房间名固定为 channelId（与网页同房）。
  Future<bool> join({required String channelId, String? password}) async {
    if (_disposed || _joining || isInRoom || _phase.isBusy) return false;
    final String? token = _auth.token;
    if (token == null) {
      _fail(VoiceFailureKind.authorization, '登录已失效，请重新登录');
      return false;
    }
    _joining = true;
    _activeChannelId = channelId;
    _activePassword = password;
    _failureKind = null;
    _errorText = null;
    _phase = VoiceConnectionPhase.requestingToken;
    _notify();

    // 本机回环签发优先：公开频道且本机服务可用时，凭站点签发的 localSession
    // 换本机 LiveKit 令牌，全程不访问 Cloudflare；私有频道需站点校验口令，仍走 /join。
    JoinResult? joinResult;
    final LocalRoomApi? localApi = _localRoomApi;
    _localDirect = false;
    _connectionNotice = null;
    if (localApi != null && (password == null || password.isEmpty)) {
      final String? localSession = _auth.localSession;
      if (localSession == null || localSession.isEmpty) {
        _connectionNotice = '未获取到本机会话凭证 · 已降级站点链路';
      } else {
        joinResult = await localApi.issueToken(
          channelId: channelId,
          localSession: localSession,
        );
        if (joinResult == null || !joinResult.hasLivekit) {
          _connectionNotice = await localApi.isAvailable()
              ? '本机服务凭证无效或需升级 · 已降级站点链路'
              : '本机服务未就绪 · 已降级站点链路';
        } else {
          _localDirect = true;
          _connectionNotice =
              '本机直连模式（不经过 Cloudflare）· 仅语音，聊天与成员管理暂不可用';
        }
      }
    }
    if (joinResult == null || !joinResult.hasLivekit) {
      try {
        joinResult = await _roomApi.join(
          token: token,
          channelId: channelId,
          password: password,
        );
      } on ApiFailure catch (err) {
        _joining = false;
        _applyApiFailure(err);
        return false;
      }
    }
    if (!joinResult.hasLivekit) {
      _joining = false;
      _fail(
        VoiceFailureKind.token,
        joinResult.notice?.isNotEmpty == true
            ? joinResult.notice!
            : '该频道暂未提供可用的语音连接（可能为 Cloudflare SFU 降级模式），请稍后重试。',
      );
      return false;
    }
    // 契约校验：房间名必须等于 channelId。
    if (joinResult.channelId != channelId) {
      _joining = false;
      _fail(VoiceFailureKind.token, '房间凭据校验失败：房间名与频道不一致');
      return false;
    }

    _phase = VoiceConnectionPhase.connecting;
    _notify();

    // 桌面端若本机 LiveKit 与站点令牌共用密钥，直连 127.0.0.1 绕开公网隧道；
    // 探测失败（如移动端、本机未装 LiveKit、密钥不同）时原样使用站点下发地址。
    final String connectUrl = await preferLocalLivekit(
      joinResult.url!,
      token: joinResult.token,
    );

    try {
      await _gateway
          .connect(
            VoiceGatewayConnectRequest(
              url: connectUrl,
              token: joinResult.token!,
              roomName: channelId,
              iceServers: joinResult.iceServers,
            ),
          )
          .timeout(_connectTimeout);
      if (_disposed) return false;
      _phase = VoiceConnectionPhase.connected;
      _errorText = null;
      _failureKind = null;
      _joining = false;
      await _persistPreference(lastChannelId: channelId);
      if (joinResult.hasChatSocket) {
        await _chat.attach(
          channelId: channelId,
          wsUrl: joinResult.wsUrl!,
          selfId: _auth.user?.id,
          bearerToken: token,
        );
      }
      _notify();
      return true;
    } on TimeoutException {
      await _safeDisconnect();
      _fail(VoiceFailureKind.timeout, '连接语音服务器超时，请检查网络后重试');
      return false;
    } on VoiceGatewayFailure catch (failure) {
      await _safeDisconnect();
      _fail(failure.kind, describeVoiceFailure(failure, kind: failure.kind));
      return false;
    } on Object catch (error) {
      await _safeDisconnect();
      _fail(classifyConnectFailure(error), describeVoiceFailure(error));
      return false;
    } finally {
      _joining = false;
      _notify();
    }
  }

  /// 主动离开房间并释放麦克风。
  Future<void> leave() async {
    if (_phase == VoiceConnectionPhase.idle) return;
    _leaving = true;
    try {
      await _gateway.disconnect();
    } catch (_) {
      // 断开失败不影响本地状态复位。
    } finally {
      _leaving = false;
      _phase = VoiceConnectionPhase.idle;
      _failureKind = null;
      _errorText = null;
      _localDirect = false;
      _connectionNotice = null;
      _participants = <VoiceParticipant>[];
      _localIdentity = null;
      _micEnabled = false;
      _deafened = false;
      _audioInputs = <VoiceAudioDevice>[];
      _audioOutputs = <VoiceAudioDevice>[];
      _selectedAudioInputId = null;
      _selectedAudioOutputId = null;
      _resetPtt();
      await _chat.detach();
      _screenShareEnabled = false;
      _localShareTrack = null;
      _remoteShares.clear();
      await _persistPreference(lastChannelId: null);
      _notify();
    }
  }

  /// 重新申请凭据并连接（Token 过期或连接失败后使用）。
  Future<bool> retry() async {
    final String? channelId = _activeChannelId;
    final String? password = _activePassword;
    if (channelId == null) return false;
    if (isInRoom) await leave();
    return join(channelId: channelId, password: password);
  }

  /// 启动恢复：若偏好开启且记录了上次频道，自动回房。
  Future<bool> restoreIfNeeded() async {
    await _rejoinReady;
    if (!_preference.enabled) return false;
    final String? last = _preference.lastChannelId;
    if (last == null || last.isEmpty) return false;
    if (!_auth.isAuthenticated) return false;
    return join(channelId: last);
  }

  // ── 麦克风 / 闭麦 ───────────────────────────────────────────────────────

  Future<bool> toggleMicrophone() => _setMicrophone(!_micEnabled);

  Future<bool> _setMicrophone(bool desired) async {
    if (_disposed || _micBusy) return false;
    if (!isInRoom) return false;
    if (desired == _micEnabled) return true;
    _micBusy = true;
    _notify();
    try {
      await _gateway.setMicrophoneEnabled(desired);
      _micEnabled = desired;
      _errorText = null;
      _updateLocal(micEnabled: desired);
      return true;
    } on VoiceGatewayFailure catch (failure) {
      _errorText = describeVoiceFailure(failure, kind: failure.kind);
      return false;
    } on Object catch (error) {
      _errorText = describeVoiceFailure(error);
      return false;
    } finally {
      _micBusy = false;
      _notify();
    }
  }

  /// 闭麦：同时静音本地麦克风与所有远端输出。
  Future<bool> toggleDeafen() async {
    final bool desired = !_deafened;
    if (!isInRoom) return false;
    _deafened = desired;
    if (desired) {
      for (final VoiceParticipant p in _participants) {
        if (!p.isLocal) await _gateway.setParticipantVolume(p.identity, 0);
      }
    } else {
      for (final VoiceParticipant p in _participants) {
        if (!p.isLocal) {
          await _gateway.setParticipantVolume(
            p.identity,
            _participantVolumes[p.identity] ?? 1.0,
          );
        }
      }
    }
    _notify();
    return true;
  }

  // ── 设备与采集处理 ─────────────────────────────────────────────────────

  Future<void> loadAudioDevices() async {
    if (_disposed || !isInRoom || _audioSettingsBusy) return;
    _audioSettingsBusy = true;
    _notify();
    try {
      final List<List<VoiceAudioDevice>> results =
          await Future.wait(<Future<List<VoiceAudioDevice>>>[
            _gateway.listAudioDevices(VoiceAudioDeviceKind.input),
            _gateway.listAudioDevices(VoiceAudioDeviceKind.output),
          ]);
      _audioInputs = results[0];
      _audioOutputs = results[1];
      if (_selectedAudioInputId != null &&
          !_audioInputs.any(
            (VoiceAudioDevice d) => d.id == _selectedAudioInputId,
          )) {
        _selectedAudioInputId = null;
      }
      if (_selectedAudioOutputId != null &&
          !_audioOutputs.any(
            (VoiceAudioDevice d) => d.id == _selectedAudioOutputId,
          )) {
        _selectedAudioOutputId = null;
      }
    } on Object catch (error) {
      _errorText = describeVoiceFailure(error);
    } finally {
      _audioSettingsBusy = false;
      _notify();
    }
  }

  Future<bool> selectAudioInput(String deviceId) async {
    VoiceAudioDevice? found;
    for (final VoiceAudioDevice d in _audioInputs) {
      if (d.id == deviceId) {
        found = d;
        break;
      }
    }
    if (found == null) return false;
    final VoiceAudioDevice device = found;
    final bool ok = await _runAudioAction(
      () => _gateway.selectAudioDevice(device),
      onSuccess: () => _selectedAudioInputId = deviceId,
    );
    if (ok) {
      await _persistSettings();
    }
    return ok;
  }

  Future<bool> selectAudioOutput(String deviceId) async {
    VoiceAudioDevice? found;
    for (final VoiceAudioDevice d in _audioOutputs) {
      if (d.id == deviceId) {
        found = d;
        break;
      }
    }
    if (found == null) return false;
    final VoiceAudioDevice device = found;
    final bool ok = await _runAudioAction(
      () => _gateway.selectAudioDevice(device),
      onSuccess: () => _selectedAudioOutputId = deviceId,
    );
    if (ok) await _persistSettings();
    return ok;
  }

  Future<bool> setAudioProcessing(VoiceAudioProcessingOptions options) async {
    if (options == _processing) return true;
    final bool ok = await _runAudioAction(
      () => _gateway.applyAudioProcessing(options),
      onSuccess: () => _processing = options,
    );
    if (ok) await _persistSettings();
    return ok;
  }

  // ── PTT / 门限 / 说话方式 ────────────────────────────────────────────────

  Future<bool> setPttEnabled(bool enabled) async {
    if (_pttEnabled == enabled && _mode == _pttMode(enabled)) return true;
    _pttEnabled = enabled;
    _mode = _pttMode(enabled);
    _preferenceDirty = true;
    if (enabled && _pttKey == null) _pttKey = LogicalKeyboardKey.f8;
    if (!enabled && _pttHeld) {
      _pttHeld = false;
      unawaited(_setPttMicrophone(false));
    }
    _notify();
    await _persistSettings();
    await _persistPreference();
    return true;
  }

  static VoiceActivationMode _pttMode(bool enabled) => enabled
      ? VoiceActivationMode.pushToTalk
      : VoiceActivationMode.voiceActivation;

  Future<bool> setPttKey(LogicalKeyboardKey key) async {
    if (!isPttKeyAllowed(key)) return false;
    _pttKey = key;
    _notify();
    await _persistSettings();
    return true;
  }

  /// 同步校验：是否允许作为 PTT 绑定键（修饰键除外）。
  bool isPttKeyAllowed(LogicalKeyboardKey key) => !_isModifierKey(key);

  bool handlePttKey(LogicalKeyboardKey key, {required bool pressed}) {
    final LogicalKeyboardKey? bound = _pttKey;
    if (!_pttEnabled || bound == null || key.keyId != bound.keyId) return false;
    if (!pressed) {
      if (!_pttHeld) return true;
      _pttHeld = false;
      _notify();
      if (_pttOpenedMic) unawaited(_setPttMicrophone(false));
      return true;
    }
    if (_pttHeld) return true;
    _pttHeld = true;
    if (!_micEnabled && isInRoom) {
      _pttOpenedMic = true;
      unawaited(_setPttMicrophone(true));
    }
    _notify();
    return true;
  }

  Future<void> _setPttMicrophone(bool enabled) async {
    if (_pttMicChanging) return;
    _pttMicChanging = true;
    try {
      await _setMicrophone(enabled);
    } finally {
      _pttMicChanging = false;
      if (!_pttHeld && _pttOpenedMic) {
        _pttOpenedMic = false;
        if (_micEnabled) await _setMicrophone(false);
      }
    }
  }

  void setMode(VoiceActivationMode mode) {
    if (_mode == mode) return;
    _mode = mode;
    _preferenceDirty = true;
    _pttEnabled = mode == VoiceActivationMode.pushToTalk;
    if (_pttEnabled && _pttKey == null) _pttKey = LogicalKeyboardKey.f8;
    _notify();
    unawaited(_persistPreference());
    unawaited(_persistSettings());
  }

  void setNoiseGateThreshold(double threshold) {
    _noiseGateThreshold = VoiceGate.clampThreshold(threshold);
    _preferenceDirty = true;
    _notify();
    unawaited(_persistPreference());
  }

  Future<bool> setSoundsEnabled(bool enabled) async {
    if (_soundsEnabled == enabled) return true;
    _soundsEnabled = enabled;
    _notify();
    await _persistSettings();
    return true;
  }

  Future<bool> setParticipantVolume(String identity, double volume) async {
    if (_disposed || !isInRoom || identity == _localIdentity) return false;
    final double clamped = volume.clamp(0.0, 2.0).toDouble();
    try {
      await _gateway.setParticipantVolume(identity, clamped);
      _participantVolumes[identity] = clamped;
      if (_soloIdentity == identity && clamped <= 0) {
        // 独占监听成员被拉到静音，关闭独占。
        _soloIdentity = null;
      }
      _errorText = null;
      _notify();
      await _persistSettings();
      return true;
    } on VoiceGatewayFailure catch (failure) {
      _errorText = describeVoiceFailure(failure, kind: failure.kind);
      _notify();
      return false;
    } on Object catch (error) {
      _errorText = describeVoiceFailure(error);
      _notify();
      return false;
    }
  }

  /// 单人放大监听：只保留 [identity] 的输出，其余远端静音；再点一次取消独占。
  Future<bool> toggleSoloListen(String identity) async {
    if (_disposed || !isInRoom || identity == _localIdentity) return false;
    if (_soloIdentity == identity) {
      await clearSoloListen();
      return true;
    }
    _soloIdentity = identity;
    for (final VoiceParticipant p in List.of(_participants)) {
      if (p.isLocal) continue;
      final double volume = p.identity == identity
          ? (_participantVolumes[p.identity] ?? 1.0)
          : 0.0;
      try {
        await _gateway.setParticipantVolume(p.identity, volume);
      } catch (_) {
        // 成员可能尚未订阅轨道；加入事件会再次应用音量。
      }
    }
    _notify();
    return true;
  }

  /// 取消独占监听：按保存偏好恢复所有远端音量。
  Future<void> clearSoloListen() async {
    _soloIdentity = null;
    for (final VoiceParticipant p in List.of(_participants)) {
      if (p.isLocal) continue;
      try {
        await _gateway.setParticipantVolume(
          p.identity,
          _participantVolumes[p.identity] ?? 1.0,
        );
      } catch (_) {
        // 忽略未订阅轨道。
      }
    }
    _notify();
  }

  /// 开关自动回房偏好（重启登录后是否回到上次频道）。
  Future<void> setRejoinEnabled(bool enabled) async {
    final RejoinPreference next = _preference.copyWith(enabled: enabled);
    _preference = next;
    _preferenceDirty = true;
    try {
      await _rejoinStore?.save(next);
    } catch (_) {
      // 持久化失败不改变当前偏好。
    }
    _notify();
  }

  // ── 屏幕共享 ────────────────────────────────────────────────────────────

  /// 开始/停止本机屏幕共享；档位由 [shareQuality] 决定。
  Future<bool> toggleScreenShare() async {
    if (_disposed || !isInRoom) return false;
    final bool desired = !_screenShareEnabled;
    try {
      await _gateway.setScreenShareEnabled(
        desired,
        options: _shareQuality.options,
      );
      _screenShareEnabled = desired;
      _errorText = null;
      _notify();
      return true;
    } on Object catch (error) {
      _errorText = describeVoiceFailure(error);
      _notify();
      return false;
    }
  }

  /// 选择共享分辨率/帧率/码率档位；仅在下次开启共享时生效。
  void setShareQuality(VoiceScreenShareQuality quality) {
    _shareQuality = quality;
    _notify();
  }

  // ── 事件归约 ───────────────────────────────────────────────────────────

  void _onGatewayEvent(VoiceGatewayEvent event) {
    if (_disposed) return;
    switch (event) {
      case VoiceRoomConnectedEvent():
        _localIdentity = event.localIdentity;
        _participants = List<VoiceParticipant>.of(event.participants);
        for (final VoiceParticipant p in event.participants) {
          if (p.isLocal) _micEnabled = !p.isMuted;
        }
        _phase = VoiceConnectionPhase.connected;
        _failureKind = null;
        _errorText = null;
        _sortParticipants();
        unawaited(_applyInitialAudioSettings());
      case VoiceParticipantJoinedEvent():
        _upsert(event.participant);
        if (!event.participant.isLocal) {
          unawaited(_applySavedVolume(event.participant.identity));
        }
      case VoiceParticipantUpdatedEvent():
        _updateKnown(event.participant);
      case VoiceParticipantLeftEvent():
        _participants.removeWhere(
          (VoiceParticipant p) => p.identity == event.identity,
        );
        if (_soloIdentity == event.identity) _soloIdentity = null;
      case VoiceActiveSpeakersChangedEvent():
        _applySpeakers(event.identities);
      case VoiceAudioDevicesChangedEvent():
        if (isInRoom) unawaited(loadAudioDevices());
      case VoiceTransportPhaseChangedEvent():
        if (event.phase == VoiceConnectionPhase.reconnecting &&
            _phase == VoiceConnectionPhase.connected) {
          _phase = VoiceConnectionPhase.reconnecting;
        } else if (event.phase == VoiceConnectionPhase.connected &&
            _phase == VoiceConnectionPhase.reconnecting) {
          _phase = VoiceConnectionPhase.connected;
        }
      case VoiceTransportDisconnectedEvent():
        if (_leaving) return;
        _phase = VoiceConnectionPhase.failed;
        _failureKind = VoiceFailureKind.signaling;
        _errorText = '语音连接已断开（${event.reason ?? ''}），可以重试重新加入。';
        _micEnabled = false;
        _resetPtt();
      case VoiceDataReceivedEvent():
        break;
      case VoiceScreenShareChangedEvent():
        _screenShareEnabled = event.enabled;
        _localShareTrack = event.enabled ? event.track : null;
      case VoiceRemoteScreenShareEvent():
        if (event.enabled) {
          _remoteShares[event.identity] = event.track;
        } else {
          _remoteShares.remove(event.identity);
        }
      case VoiceRemoteCameraEvent():
        break;
    }
    _soundTracker.update(
      inRoom: isInRoom,
      reconnecting: _phase == VoiceConnectionPhase.reconnecting,
      remoteIdentities: _participants
          .where((VoiceParticipant p) => !p.isLocal)
          .map((VoiceParticipant p) => p.identity),
      soundsEnabled: _soundsEnabled,
    );
    _notify();
  }

  void _upsert(VoiceParticipant participant) {
    final int index = _participants.indexWhere(
      (VoiceParticipant p) => p.identity == participant.identity,
    );
    if (index < 0) {
      _participants.add(participant);
    } else {
      _participants[index] = participant;
    }
    _sortParticipants();
  }

  void _updateKnown(VoiceParticipant participant) {
    final int index = _participants.indexWhere(
      (VoiceParticipant p) => p.identity == participant.identity,
    );
    if (index < 0) return;
    _participants[index] = participant;
    if (participant.isLocal) _micEnabled = !participant.isMuted;
    _sortParticipants();
  }

  void _updateLocal({required bool micEnabled}) {
    final int index = _participants.indexWhere(
      (VoiceParticipant p) => p.isLocal,
    );
    if (index < 0) return;
    _participants[index] = _participants[index].copyWith(isMuted: !micEnabled);
    _sortParticipants();
  }

  void _applySpeakers(Set<String> identities) {
    _participants = <VoiceParticipant>[
      for (final VoiceParticipant p in _participants)
        p.copyWith(isSpeaking: identities.contains(p.identity)),
    ];
    _sortParticipants();
  }

  void _sortParticipants() {
    _participants.sort((VoiceParticipant a, VoiceParticipant b) {
      if (a.isLocal != b.isLocal) return a.isLocal ? -1 : 1;
      if (a.isSpeaking != b.isSpeaking) return a.isSpeaking ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  }

  // ── 持久化 ────────────────────────────────────────────────────────────

  Future<void> _restoreSettings() async {
    final VoiceSettingsStore? store = _settingsStore;
    if (store == null) return;
    try {
      final VoiceSettings? settings = await store.load();
      if (settings == null || _disposed) return;
      _processing = settings.processing;
      _selectedAudioInputId = settings.inputDeviceId;
      _selectedAudioOutputId = settings.outputDeviceId;
      _pttEnabled = settings.pttEnabled;
      _pttKey =
          settings.pttKey ??
          (settings.pttEnabled ? LogicalKeyboardKey.f8 : null);
      _participantVolumes
        ..clear()
        ..addAll(settings.participantVolumes);
      _soundsEnabled = settings.soundsEnabled;
      _notify();
    } catch (_) {
      // 读取失败按无设置处理。
    }
  }

  Future<void> _restorePreference() async {
    final RejoinStore? store = _rejoinStore;
    if (store == null) return;
    try {
      final RejoinPreference loaded = await store.load();
      // 装载期间内存偏好可能已被修改，不回写覆盖。
      if (!_preferenceDirty) {
        _preference = loaded;
        _noiseGateThreshold = loaded.noiseGateThreshold;
        _mode = loaded.mode;
      }
      _notify();
    } catch (_) {
      // 读取失败按默认偏好。
    }
  }

  Future<void> _persistSettings() async {
    final VoiceSettingsStore? store = _settingsStore;
    if (store == null) return;
    try {
      await store.save(
        VoiceSettings(
          processing: _processing,
          inputDeviceId: _selectedAudioInputId,
          outputDeviceId: _selectedAudioOutputId,
          pttEnabled: _pttEnabled,
          pttKeyId: _pttKey?.keyId,
          pttKeyLabel: _pttKey?.keyLabel,
          participantVolumes: Map<String, double>.unmodifiable(
            _participantVolumes,
          ),
          soundsEnabled: _soundsEnabled,
        ),
      );
    } catch (_) {
      // 设置持久化失败不影响当前会话。
    }
  }

  Future<void> _persistPreference({String? lastChannelId}) async {
    final RejoinStore? store = _rejoinStore;
    if (store == null) return;
    final RejoinPreference next = _preference.copyWith(
      lastChannelId: lastChannelId,
      noiseGateThreshold: _noiseGateThreshold,
      mode: _mode,
    );
    _preference = next;
    try {
      await store.save(next);
    } catch (_) {
      // 偏好持久化尽力而为。
    }
  }

  Future<void> _applyInitialAudioSettings() async {
    if (_disposed || !isInRoom) return;
    await loadAudioDevices();
    await _settingsReady;
    if (_disposed || !isInRoom) return;
    if (_selectedAudioInputId != null &&
        _audioInputs.any(
          (VoiceAudioDevice d) => d.id == _selectedAudioInputId,
        )) {
      await selectAudioInput(_selectedAudioInputId!);
    }
    if (_selectedAudioOutputId != null &&
        supportsOutputSelection &&
        _audioOutputs.any(
          (VoiceAudioDevice d) => d.id == _selectedAudioOutputId,
        )) {
      await selectAudioOutput(_selectedAudioOutputId!);
    }
    for (final VoiceParticipant p in List.of(_participants)) {
      if (!p.isLocal) await _applySavedVolume(p.identity);
    }
  }

  Future<void> _applySavedVolume(String identity) async {
    final double? saved = _participantVolumes[identity];
    double? volume;
    if (_soloIdentity != null) {
      volume = identity == _soloIdentity ? (saved ?? 1.0) : 0.0;
    } else if (saved != null) {
      volume = saved;
    }
    if (volume == null) return;
    try {
      await _gateway.setParticipantVolume(identity, volume);
    } catch (_) {
      // 成员可能已离开或轨道尚未订阅。
    }
  }

  Future<bool> _runAudioAction(
    Future<void> Function() action, {
    void Function()? onSuccess,
  }) async {
    if (_disposed || !isInRoom) return false;
    if (_audioSettingsBusy) return false;
    _audioSettingsBusy = true;
    _notify();
    try {
      await action();
      onSuccess?.call();
      _errorText = null;
      return true;
    } on VoiceGatewayFailure catch (failure) {
      _errorText = describeVoiceFailure(failure, kind: failure.kind);
      return false;
    } on Object catch (error) {
      _errorText = describeVoiceFailure(error);
      return false;
    } finally {
      _audioSettingsBusy = false;
      _notify();
    }
  }

  void _applyApiFailure(AppError error) {
    _failureKind = switch (error.code) {
      'unauthorized' => VoiceFailureKind.authorization,
      'forbidden' => VoiceFailureKind.authorization,
      _ => VoiceFailureKind.token,
    };
    _errorText = error.safeMessage;
    _phase = VoiceConnectionPhase.failed;
    if (error.code == 'unauthorized') _auth.reportUnauthorized();
    _notify();
  }

  void _fail(VoiceFailureKind kind, String message) {
    _failureKind = kind;
    _errorText = message;
    _phase = VoiceConnectionPhase.failed;
    _notify();
  }

  Future<void> _safeDisconnect() async {
    try {
      await _gateway.disconnect();
    } catch (_) {
      // 清理阶段异常不改变失败分类。
    }
    _participants = <VoiceParticipant>[];
    _localIdentity = null;
    _micEnabled = false;
    _audioInputs = <VoiceAudioDevice>[];
    _audioOutputs = <VoiceAudioDevice>[];
    _resetPtt();
  }

  void _resetPtt() {
    _pttHeld = false;
    _pttOpenedMic = false;
    _pttMicChanging = false;
  }

  static bool _isModifierKey(LogicalKeyboardKey key) {
    return key == LogicalKeyboardKey.shiftLeft ||
        key == LogicalKeyboardKey.shiftRight ||
        key == LogicalKeyboardKey.controlLeft ||
        key == LogicalKeyboardKey.controlRight ||
        key == LogicalKeyboardKey.altLeft ||
        key == LogicalKeyboardKey.altRight ||
        key == LogicalKeyboardKey.metaLeft ||
        key == LogicalKeyboardKey.metaRight ||
        key == LogicalKeyboardKey.capsLock ||
        key == LogicalKeyboardKey.fn;
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_subscription?.cancel());
    _subscription = null;
    unawaited(_gateway.dispose());
    _chat.dispose();
    super.dispose();
  }
}
