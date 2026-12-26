/// 语音房间控制器：加入许可 → 短期 Token → LiveKit 连接 → 房间状态归约。
///
/// 状态机（D-01/D-03）：
/// `idle → requestingToken → connecting → connected ⇄ reconnecting`
/// 任一步失败进入 `failed`，保留失败分类与可展示文案，支持重试；
/// 用户主动 [leave] 回到 `idle`，不会误报为连接失败。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/voice_failure_mapping.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

class VoiceRoomController extends ChangeNotifier {
  VoiceRoomController({
    required AppSessionController session,
    required VoiceRoomGateway gateway,
    VoiceSettingsStore? settingsStore,
    Duration connectTimeout = const Duration(seconds: 25),
  })  : _session = session,
        _gateway = gateway,
        _settingsStore = settingsStore,
        _connectTimeout = connectTimeout {
    _subscription = _gateway.events.listen(_onGatewayEvent);
    if (_settingsStore != null) {
      _settingsReady = _restoreSettings();
    }
  }

  final AppSessionController _session;
  final VoiceRoomGateway _gateway;
  final VoiceSettingsStore? _settingsStore;
  final Duration _connectTimeout;

  /// 聊天刷新信号的 topic；消息体只包含频道与消息 ID，不承载正文。
  static const String chatSignalTopic = 'zfvoice.chat';
  static const int chatSignalVersion = 1;

  final StreamController<void> _chatUpdates =
      StreamController<void>.broadcast();

  /// 其他成员通过数据通道通知“频道有新消息”，界面据此拉取最新一页。
  Stream<void> get chatUpdates => _chatUpdates.stream;

  /// 本地设置读取完成；测试可等待它，确保恢复值已应用。
  Future<void> _settingsReady = Future<void>.value();

  Future<void> get settingsReady => _settingsReady;

  bool _settingsTouched = false;

  StreamSubscription<VoiceGatewayEvent>? _subscription;

  VoiceConnectionPhase _phase = VoiceConnectionPhase.idle;

  /// 当前连接阶段。
  VoiceConnectionPhase get phase => _phase;

  VoiceFailureKind? _failureKind;

  /// 最近一次失败的分类（`failed` 阶段有效）。
  VoiceFailureKind? get failureKind => _failureKind;

  String? _errorText;

  /// 可展示的失败文案（已脱敏，可能包含下一步建议）。
  String? get errorText => _errorText;

  List<VoiceParticipant> _participants = <VoiceParticipant>[];

  /// 房间内参与者（本地成员在前，正在说话者优先）。
  List<VoiceParticipant> get participants =>
      List<VoiceParticipant>.unmodifiable(_participants);

  String? _localIdentity;

  /// 本地参与者在房间内的 identity。
  String? get localIdentity => _localIdentity;

  bool _screenSharing = false;
  bool _screenShareBusy = false;
  Object? _localScreenShareTrack;
  VoiceScreenShareQuality _screenShareQuality = VoiceScreenShareQuality.p1080;

  final Map<String, Object> _remoteScreenShares = <String, Object>{};
  final Map<String, Object> _remoteCameras = <String, Object>{};

  /// 远端成员摄像头画面（SDK 轨道的不透明引用），用于直播观看渲染。
  Map<String, Object> get remoteCameras =>
      Map<String, Object>.unmodifiable(_remoteCameras);

  /// 当前平台是否支持屏幕共享。
  bool get supportsScreenShare => _gateway.supportsScreenShare;

  /// 本机是否正在共享屏幕。
  bool get screenSharing => _screenSharing;

  /// 屏幕共享操作是否进行中。
  bool get screenShareBusy => _screenShareBusy;

  /// 本机共享轨道（SDK 对象，仅交给预览控件）。
  Object? get localScreenShareTrack => _localScreenShareTrack;

  /// 当前屏幕共享画质档位。
  VoiceScreenShareQuality get screenShareQuality => _screenShareQuality;

  /// 远端成员共享轨道（identity → SDK 视频轨道）。
  Map<String, Object> get remoteScreenShares =>
      Map<String, Object>.unmodifiable(_remoteScreenShares);

  String? _roomName;

  /// LiveKit 房间名（来自控制平面响应）。
  String? get roomName => _roomName;

  bool _canPublish = false;
  bool _canSubscribe = false;

  /// Token 是否允许发布麦克风（服务端派生，客户端不可自报）。
  bool get canPublish => _canPublish;

  /// Token 是否允许订阅音频。
  bool get canSubscribe => _canSubscribe;

  bool _micEnabled = false;
  bool _micBusy = false;

  /// 本地麦克风是否处于开启状态。
  bool get micEnabled => _micEnabled;

  /// 麦克风切换请求进行中。
  bool get micBusy => _micBusy;

  bool _joining = false;

  /// 加入流程（两次 HTTP + 一次媒体连接）进行中。
  bool get isJoining => _joining;

  List<VoiceAudioDevice> _audioInputs = <VoiceAudioDevice>[];
  List<VoiceAudioDevice> _audioOutputs = <VoiceAudioDevice>[];

  /// 系统可用的麦克风列表（进入房间后枚举）。
  List<VoiceAudioDevice> get audioInputs =>
      List<VoiceAudioDevice>.unmodifiable(_audioInputs);

  /// 系统可用的扬声器列表（桌面端才可能非空）。
  List<VoiceAudioDevice> get audioOutputs =>
      List<VoiceAudioDevice>.unmodifiable(_audioOutputs);

  String? _selectedAudioInputId;
  String? _selectedAudioOutputId;

  /// 上次持久化的设备选择；进房后优先恢复（设备不存在则丢弃）。
  String? _savedAudioInputId;
  String? _savedAudioOutputId;

  bool _pttEnabled = false;
  LogicalKeyboardKey? _pttKey;
  bool _pttHeld = false;
  bool _pttOpenedMic = false;
  bool _pttMicChanging = false;

  final Map<String, double> _participantVolumes = <String, double>{};
  bool _soundsEnabled = true;

  /// 已选择的麦克风；`null` 表示使用系统默认。
  String? get selectedAudioInputId => _selectedAudioInputId;

  /// 已选择的扬声器；`null` 表示使用系统默认。
  String? get selectedAudioOutputId => _selectedAudioOutputId;

  VoiceAudioProcessingOptions _processing = const VoiceAudioProcessingOptions();

  /// 当前麦克风采集处理选项（关闭麦克风时修改会在下次开启时生效）。
  VoiceAudioProcessingOptions get processing => _processing;

  bool _audioSettingsBusy = false;

  /// 设备枚举失败时写入的文案；仅用于成功刷新后精确清除，避免覆盖其他错误。
  String? _deviceLoadError;

  /// 设备枚举/切换/处理选项应用进行中。
  bool get audioSettingsBusy => _audioSettingsBusy;

  /// 当前平台是否支持切换扬声器（桌面端）。
  bool get supportsOutputSelection => _gateway.supportsOutputSelection;

  /// 是否启用按键通话（PTT）。
  bool get pttEnabled => _pttEnabled;

  /// PTT 绑定的按键；未设置时为 null。
  LogicalKeyboardKey? get pttKey => _pttKey;

  /// 当前是否按住 PTT 键（用于界面提示）。
  bool get pttHeld => _pttHeld;

  /// 某个远端成员的播放音量；未单独设置时为 1.0。
  double participantVolume(String identity) =>
      _participantVolumes[identity] ?? 1.0;

  /// 是否播放成员加入/离开提示音。
  bool get soundsEnabled => _soundsEnabled;

  bool _leaving = false;
  bool _disposed = false;

  String? _activeChannelId;
  String? _activePassword;
  String? _activeLivestreamId;

  /// 最近一次加入的频道（供 [retry] 使用）。
  String? get activeChannelId => _activeChannelId;

  /// 正在观看的直播（观众模式），非直播观看时为 null。
  String? get activeLivestreamId => _activeLivestreamId;

  /// 以观众身份观看直播：只申请 viewer-token 并订阅，不加入频道、不发布麦克风。
  Future<bool> joinLivestream(String livestreamId) async {
    if (_disposed || _joining || _phase.isInRoom || _phase.isBusy) {
      return false;
    }
    _joining = true;
    _activeLivestreamId = livestreamId;
    _activeChannelId = null;
    _activePassword = null;
    _failureKind = null;
    _errorText = null;
    _canPublish = false;
    _canSubscribe = true;
    _phase = VoiceConnectionPhase.requestingToken;
    _notify();

    final Result<LiveKitTokenResult> tokenResult =
        await _session.client.livestreams.issueViewerToken(livestreamId);
    return _connectWithToken(tokenResult);
  }

  /// 加入语音频道并建立媒体连接；成功返回 true。
  ///
  /// 服务端会在加入许可与 Token 两步分别校验密码、白名单、封禁与容量。
  Future<bool> join({required String channelId, String? password}) async {
    if (_disposed || _joining || _phase.isInRoom || _phase.isBusy) {
      return false;
    }
    _joining = true;
    _activeChannelId = channelId;
    _activePassword = password;
    _activeLivestreamId = null;
    _failureKind = null;
    _errorText = null;
    _phase = VoiceConnectionPhase.requestingToken;
    _notify();

    final Result<ChannelJoinResult> joinResult =
        await _session.client.channels.join(
      channelId,
      request: JoinChannelRequest(
        channelPassword: password == null || password.isEmpty ? null : password,
      ),
    );
    ChannelJoinResult? joinedValue;
    AppError? joinError;
    joinResult.when(
      success: (ChannelJoinResult value) => joinedValue = value,
      failure: (AppError error) => joinError = error,
    );
    final ChannelJoinResult? joined = joinedValue;
    if (joined == null) {
      _joining = false;
      _applyApiFailure(
        joinError ??
            const ApiFailure(
              code: ContractErrorCodes.internalError,
              message: '加入频道失败',
            ),
      );
      return false;
    }
    _roomName = joined.roomName;
    _canPublish = joined.canPublish;
    _canSubscribe = joined.canSubscribe;

    final Result<LiveKitTokenResult> tokenResult =
        await _session.client.liveKit.issueToken(channelId);
    return _connectWithToken(tokenResult);
  }

  /// 应用 Token 结果并建立媒体连接；失败时写入分类错误并返回 false。
  Future<bool> _connectWithToken(Result<LiveKitTokenResult> tokenResult) async {
    LiveKitTokenResult? tokenValue;
    AppError? tokenError;
    tokenResult.when(
      success: (LiveKitTokenResult value) => tokenValue = value,
      failure: (AppError error) => tokenError = error,
    );
    final LiveKitTokenResult? token = tokenValue;
    if (token == null) {
      _joining = false;
      _applyApiFailure(
        tokenError ??
            const ApiFailure(
              code: ContractErrorCodes.internalError,
              message: '获取语音凭据失败',
            ),
      );
      return false;
    }
    _canPublish = token.canPublish;
    _canSubscribe = token.canSubscribe;
    _roomName = token.roomName;

    _phase = VoiceConnectionPhase.connecting;
    _notify();

    try {
      await _gateway
          .connect(VoiceGatewayConnectRequest(
            url: token.url,
            token: token.token,
            roomName: token.roomName,
            iceServers: token.iceServers,
          ))
          .timeout(_connectTimeout);
      if (_disposed) {
        return false;
      }
      _phase = VoiceConnectionPhase.connected;
      _errorText = null;
      _failureKind = null;
      return true;
    } on TimeoutException {
      await _safeDisconnect();
      _fail(
          VoiceFailureKind.timeout,
          describeVoiceFailure(
            TimeoutException('连接语音服务器超时'),
            kind: VoiceFailureKind.timeout,
          ));
      return false;
    } on VoiceGatewayFailure catch (failure) {
      await _safeDisconnect();
      _fail(failure.kind, describeVoiceFailure(failure, kind: failure.kind));
      return false;
    } catch (error) {
      await _safeDisconnect();
      _fail(classifyConnectFailure(error), describeVoiceFailure(error));
      return false;
    } finally {
      _joining = false;
      _notify();
    }
  }

  /// 主动离开房间并释放媒体资源。
  Future<void> leave() async {
    if (_phase == VoiceConnectionPhase.idle) {
      return;
    }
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
      _participants = <VoiceParticipant>[];
      _localIdentity = null;
      _roomName = null;
      _micEnabled = false;
      _canPublish = false;
      _canSubscribe = false;
      _audioInputs = <VoiceAudioDevice>[];
      _audioOutputs = <VoiceAudioDevice>[];
      _selectedAudioInputId = null;
      _selectedAudioOutputId = null;
      _deviceLoadError = null;
      _resetPttState();
      _notify();
    }
  }

  /// 重新申请 Token 并连接（Token 过期或连接失败后使用）。
  Future<bool> retry() async {
    final String? livestreamId = _activeLivestreamId;
    final String? channelId = _activeChannelId;
    if (channelId == null && livestreamId == null) {
      return false;
    }
    final String? password = _activePassword;
    if (_phase.isInRoom) {
      await leave();
    } else {
      await _safeDisconnect();
      _resetRoomState();
    }
    if (channelId == null) {
      return joinLivestream(livestreamId!);
    }
    return join(channelId: channelId, password: password);
  }

  /// 切换本地麦克风；成功返回 true。
  Future<bool> toggleMicrophone() => _setMicrophone(!_micEnabled);

  Future<bool> _setMicrophone(bool desired) async {
    if (_disposed || _micBusy) {
      return false;
    }
    if (!_phase.isInRoom) {
      return false;
    }
    if (desired == _micEnabled) {
      return true;
    }
    if (desired && !_canPublish) {
      _errorText = '当前语音凭据不允许发布麦克风';
      _notify();
      return false;
    }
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
    } catch (error) {
      _errorText = describeVoiceFailure(error);
      return false;
    } finally {
      _micBusy = false;
      _notify();
    }
  }

  /// 枚举系统音频设备；进入房间后自动调用，也可手动刷新。
  Future<void> loadAudioDevices() async {
    if (_disposed || !_phase.isInRoom || _audioSettingsBusy) {
      return;
    }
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
      if (_deviceLoadError != null && _errorText == _deviceLoadError) {
        _errorText = null;
      }
      _deviceLoadError = null;
    } on VoiceGatewayFailure catch (failure) {
      _deviceLoadError = describeVoiceFailure(failure, kind: failure.kind);
      _errorText = _deviceLoadError;
    } catch (error) {
      _deviceLoadError = describeVoiceFailure(error);
      _errorText = _deviceLoadError;
    } finally {
      _audioSettingsBusy = false;
      _notify();
    }
  }

  /// 切换麦克风；成功返回 true。
  Future<bool> selectAudioInput(String deviceId) async {
    VoiceAudioDevice? device;
    for (final VoiceAudioDevice candidate in _audioInputs) {
      if (candidate.id == deviceId) {
        device = candidate;
        break;
      }
    }
    if (device == null) {
      return false;
    }
    final bool ok = await _runAudioAction(
      () => _gateway.selectAudioDevice(device!),
      onSuccess: () => _selectedAudioInputId = deviceId,
    );
    if (ok) {
      _savedAudioInputId = deviceId;
      _settingsTouched = true;
      await _persistSettings();
    }
    return ok;
  }

  /// 切换扬声器；成功返回 true。
  Future<bool> selectAudioOutput(String deviceId) async {
    if (!supportsOutputSelection) {
      _errorText = '当前平台不支持切换扬声器';
      _notify();
      return false;
    }
    VoiceAudioDevice? device;
    for (final VoiceAudioDevice candidate in _audioOutputs) {
      if (candidate.id == deviceId) {
        device = candidate;
        break;
      }
    }
    if (device == null) {
      return false;
    }
    final bool ok = await _runAudioAction(
      () => _gateway.selectAudioDevice(device!),
      onSuccess: () => _selectedAudioOutputId = deviceId,
    );
    if (ok) {
      _savedAudioOutputId = deviceId;
      _settingsTouched = true;
      await _persistSettings();
    }
    return ok;
  }

  /// 应用降噪/回声消除/AGC/高通滤波；成功返回 true。
  ///
  /// 已在采集时会重启采集轨道，可能出现极短音频中断；
  /// 平台不支持的处理项不会报错，但也不会产生实际效果。
  Future<bool> setAudioProcessing(VoiceAudioProcessingOptions options) async {
    if (options == _processing) {
      return true;
    }
    _settingsTouched = true;
    final bool ok = await _runAudioAction(
      () => _gateway.applyAudioProcessing(options),
      onSuccess: () => _processing = options,
    );
    if (ok) {
      await _persistSettings();
    }
    return ok;
  }

  /// 启用/关闭按键通话；启用但未绑定按键时默认 F8。
  Future<bool> setPttEnabled(bool enabled) async {
    if (_pttEnabled == enabled) {
      return true;
    }
    _settingsTouched = true;
    _pttEnabled = enabled;
    if (enabled && _pttKey == null) {
      _pttKey = LogicalKeyboardKey.f8;
    }
    if (!enabled && _pttHeld) {
      _pttHeld = false;
      unawaited(_setPttMicrophone(false));
    }
    _notify();
    await _persistSettings();
    return true;
  }

  /// 绑定 PTT 按键；修饰键与空按键会被拒绝。
  Future<bool> setPttKey(LogicalKeyboardKey key) async {
    if (_isModifierKey(key)) {
      return false;
    }
    _settingsTouched = true;
    _pttKey = key;
    _notify();
    await _persistSettings();
    return true;
  }

  /// 调整某个远端成员的播放音量（0.0–2.0）；成功返回 true。
  Future<bool> setParticipantVolume(String identity, double volume) async {
    if (_disposed || !_phase.isInRoom || identity == _localIdentity) {
      return false;
    }
    final double clamped = volume.clamp(0.0, 2.0).toDouble();
    try {
      await _gateway.setParticipantVolume(identity, clamped);
      _participantVolumes[identity] = clamped;
      _settingsTouched = true;
      _errorText = null;
      _notify();
      await _persistSettings();
      return true;
    } on VoiceGatewayFailure catch (failure) {
      _errorText = describeVoiceFailure(failure, kind: failure.kind);
      _notify();
      return false;
    } catch (error) {
      _errorText = describeVoiceFailure(error);
      _notify();
      return false;
    }
  }

  /// 启用/关闭加入离开提示音；只影响本机播放。
  Future<bool> setSoundsEnabled(bool enabled) async {
    if (_soundsEnabled == enabled) {
      return true;
    }
    _soundsEnabled = enabled;
    _settingsTouched = true;
    _notify();
    await _persistSettings();
    return true;
  }

  /// 通知同房间成员“频道有新聊天消息”；仅发送信号，正文仍由 REST 读取。
  ///
  /// 数据通道是 best-effort：失败不影响已成功发送的聊天消息。
  Future<bool> announceChatUpdate(String messageId) async {
    final String? channelId = _activeChannelId;
    if (!_phase.isInRoom || channelId == null || messageId.isEmpty) {
      return false;
    }
    try {
      await _gateway.sendData(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'v': chatSignalVersion,
            'type': 'chat.updated',
            'channelId': channelId,
            'messageId': messageId,
          }),
        ),
        topic: chatSignalTopic,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 切换屏幕共享画质；共享进行中拒绝修改，避免中途重启采集。
  Future<bool> setScreenShareQuality(VoiceScreenShareQuality quality) async {
    if (_screenSharing) {
      _errorText = '停止共享后可调整画质';
      _notify();
      return false;
    }
    if (_screenShareQuality == quality) {
      return true;
    }
    _screenShareQuality = quality;
    _settingsTouched = true;
    _notify();
    await _persistSettings();
    return true;
  }

  /// 开始/停止本机屏幕共享；仅桌面端开放，失败保留原状态并展示错误。
  Future<bool> setScreenShareEnabled(bool enabled) async {
    if (_disposed || !_phase.isInRoom) {
      return false;
    }
    if (!supportsScreenShare) {
      _errorText = '当前平台暂不支持屏幕共享，请使用桌面端';
      _notify();
      return false;
    }
    if (_screenShareBusy) {
      return false;
    }
    _screenShareBusy = true;
    _errorText = null;
    _notify();
    try {
      await _gateway.setScreenShareEnabled(
        enabled,
        options: _screenShareQuality.options,
      );
      _screenSharing = enabled;
      if (!enabled) {
        _localScreenShareTrack = null;
      }
      _screenShareBusy = false;
      _notify();
      return true;
    } on VoiceGatewayFailure catch (failure) {
      _errorText = describeVoiceFailure(failure, kind: failure.kind);
      _screenShareBusy = false;
      _notify();
      return false;
    } catch (error) {
      _errorText = describeVoiceFailure(error);
      _screenShareBusy = false;
      _notify();
      return false;
    }
  }

  /// 处理 PTT 按键事件；返回 true 表示事件已被语音层消费。
  bool handlePttKey(LogicalKeyboardKey key, {required bool pressed}) {
    final LogicalKeyboardKey? bound = _pttKey;
    if (!_pttEnabled || bound == null || key.keyId != bound.keyId) {
      return false;
    }
    if (!pressed) {
      if (!_pttHeld) {
        return true;
      }
      _pttHeld = false;
      _notify();
      if (_pttOpenedMic) {
        unawaited(_setPttMicrophone(false));
      }
      return true;
    }
    if (_pttHeld) {
      return true;
    }
    _pttHeld = true;
    if (!_micEnabled && _phase.isInRoom && _canPublish) {
      _pttOpenedMic = true;
      unawaited(_setPttMicrophone(true));
    }
    _notify();
    return true;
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

  /// PTT 开关麦克风；若按键在开启完成前已松开，则在 finally 中补一次静音。
  Future<void> _setPttMicrophone(bool enabled) async {
    if (_pttMicChanging) {
      return;
    }
    _pttMicChanging = true;
    try {
      await _setMicrophone(enabled);
    } finally {
      _pttMicChanging = false;
      if (!_pttHeld && _pttOpenedMic) {
        _pttOpenedMic = false;
        if (_micEnabled) {
          await _setMicrophone(false);
        }
      }
    }
  }

  Future<void> _persistSettings() async {
    final VoiceSettingsStore? store = _settingsStore;
    if (store == null) {
      return;
    }
    try {
      await store.save(VoiceSettings(
        processing: _processing,
        inputDeviceId: _savedAudioInputId ?? _selectedAudioInputId,
        outputDeviceId: _savedAudioOutputId ?? _selectedAudioOutputId,
        pttEnabled: _pttEnabled,
        pttKeyId: _pttKey?.keyId,
        pttKeyLabel: _pttKey?.keyLabel,
        participantVolumes:
            Map<String, double>.unmodifiable(_participantVolumes),
        soundsEnabled: _soundsEnabled,
        screenShareQuality: _screenShareQuality,
      ));
    } catch (_) {
      // 设置持久化失败不影响当前会话。
    }
  }

  Future<void> _restoreSettings() async {
    final VoiceSettingsStore? store = _settingsStore;
    if (store == null) {
      return;
    }
    try {
      final VoiceSettings? settings = await store.load();
      if (settings == null || _disposed || _settingsTouched) {
        return;
      }
      _processing = settings.processing;
      _savedAudioInputId = settings.inputDeviceId;
      _savedAudioOutputId = settings.outputDeviceId;
      _pttEnabled = settings.pttEnabled;
      _pttKey = settings.pttKey ??
          (settings.pttEnabled ? LogicalKeyboardKey.f8 : null);
      _participantVolumes
        ..clear()
        ..addAll(settings.participantVolumes);
      _soundsEnabled = settings.soundsEnabled;
      _screenShareQuality = settings.screenShareQuality;
      _notify();
    } catch (_) {
      // 读取失败按无设置处理。
    }
  }

  /// 进房后先恢复设备与采集处理，再让用户接管。
  Future<void> _applyInitialAudioSettings() async {
    if (_disposed || !_phase.isInRoom) {
      return;
    }
    await loadAudioDevices();
    await _settingsReady;
    if (_disposed || !_phase.isInRoom) {
      return;
    }
    bool dirty = false;
    final String? inputId = _savedAudioInputId;
    if (inputId != null) {
      if (_audioInputs.any((VoiceAudioDevice d) => d.id == inputId)) {
        await selectAudioInput(inputId);
      } else {
        _savedAudioInputId = null;
        dirty = true;
      }
    }
    final String? outputId = _savedAudioOutputId;
    if (outputId != null && supportsOutputSelection) {
      if (_audioOutputs.any((VoiceAudioDevice d) => d.id == outputId)) {
        await selectAudioOutput(outputId);
      } else {
        _savedAudioOutputId = null;
        dirty = true;
      }
    }
    if (_disposed || !_phase.isInRoom) {
      return;
    }
    // 有持久化时才主动下发；否则保持网关默认，避免无意义重启采集。
    if (_settingsStore != null) {
      await _runAudioAction(() => _gateway.applyAudioProcessing(_processing));
    }
    for (final VoiceParticipant participant in _participants) {
      if (!participant.isLocal) {
        await _applySavedParticipantVolume(participant.identity);
      }
    }
    if (dirty) {
      await _persistSettings();
    }
  }

  Future<void> _applySavedParticipantVolume(String identity) async {
    final double? volume = _participantVolumes[identity];
    if (volume == null) {
      return;
    }
    try {
      await _gateway.setParticipantVolume(identity, volume);
    } catch (_) {
      // 成员可能已离开或轨道尚未订阅；网关会在后续订阅时再次应用。
    }
  }

  Future<bool> _runAudioAction(
    Future<void> Function() action, {
    void Function()? onSuccess,
  }) async {
    if (_disposed || !_phase.isInRoom) {
      return false;
    }
    if (_audioSettingsBusy) {
      return false;
    }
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
    } catch (error) {
      _errorText = describeVoiceFailure(error);
      return false;
    } finally {
      _audioSettingsBusy = false;
      _notify();
    }
  }

  void _handleDataEvent(VoiceDataReceivedEvent event) {
    if (event.topic != chatSignalTopic || _activeChannelId == null) {
      return;
    }
    try {
      final Object? decoded = jsonDecode(utf8.decode(event.payload));
      if (decoded is! Map<String, Object?>) {
        return;
      }
      if (decoded['v'] != chatSignalVersion ||
          decoded['type'] != 'chat.updated' ||
          decoded['channelId'] != _activeChannelId) {
        return;
      }
      final Object? messageId = decoded['messageId'];
      if (messageId is! String || messageId.isEmpty) {
        return;
      }
      _requestChatRefresh();
    } catch (_) {
      // 忽略非本协议的广播或损坏负载。
    }
  }

  void _requestChatRefresh() {
    if (!_chatUpdates.isClosed) {
      _chatUpdates.add(null);
    }
  }

  void _onGatewayEvent(VoiceGatewayEvent event) {
    if (_disposed) {
      return;
    }
    switch (event) {
      case VoiceRoomConnectedEvent():
        _localIdentity = event.localIdentity;
        _participants = List<VoiceParticipant>.of(event.participants);
        for (final VoiceParticipant participant in event.participants) {
          if (participant.isLocal) {
            _micEnabled = !participant.isMuted;
          }
        }
        _phase = VoiceConnectionPhase.connected;
        _failureKind = null;
        _errorText = null;
        _sortParticipants();
        unawaited(_applyInitialAudioSettings());
      case VoiceParticipantJoinedEvent():
        _upsert(event.participant);
        if (!event.participant.isLocal) {
          unawaited(_applySavedParticipantVolume(event.participant.identity));
        }
      case VoiceParticipantUpdatedEvent():
        _updateKnown(event.participant);
      case VoiceParticipantLeftEvent():
        _participants.removeWhere(
          (VoiceParticipant p) => p.identity == event.identity,
        );
        _remoteScreenShares.remove(event.identity);
        _remoteCameras.remove(event.identity);
      case VoiceScreenShareChangedEvent():
        _screenSharing = event.enabled;
        _localScreenShareTrack = event.track;
      case VoiceRemoteScreenShareEvent():
        if (event.enabled && event.track != null) {
          _remoteScreenShares[event.identity] = event.track!;
        } else {
          _remoteScreenShares.remove(event.identity);
        }
      case VoiceRemoteCameraEvent():
        if (event.enabled && event.track != null) {
          _remoteCameras[event.identity] = event.track!;
        } else {
          _remoteCameras.remove(event.identity);
        }
      case VoiceActiveSpeakersChangedEvent():
        _applySpeakers(event.identities);
      case VoiceAudioDevicesChangedEvent():
        if (_phase.isInRoom) {
          unawaited(loadAudioDevices());
        }
      case VoiceDataReceivedEvent():
        _handleDataEvent(event);
      case VoiceTransportPhaseChangedEvent():
        if (event.phase == VoiceConnectionPhase.reconnecting &&
            _phase == VoiceConnectionPhase.connected) {
          _phase = VoiceConnectionPhase.reconnecting;
        } else if (event.phase == VoiceConnectionPhase.connected &&
            _phase == VoiceConnectionPhase.reconnecting) {
          _phase = VoiceConnectionPhase.connected;
          // 断线期间可能错过数据通道提醒，恢复后主动补拉一次聊天。
          _requestChatRefresh();
        }
      case VoiceTransportDisconnectedEvent():
        if (_leaving) {
          return;
        }
        _phase = VoiceConnectionPhase.failed;
        _failureKind = VoiceFailureKind.signaling;
        _errorText = '语音连接已断开'
            '${event.reason == null ? '' : "（${event.reason}）"}\n'
            '可以重试重新加入。';
        _micEnabled = false;
        _resetPttState();
    }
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
    if (index < 0) {
      // 未见过该成员时忽略更新，避免把已离开的成员重新“复活”。
      return;
    }
    _participants[index] = participant;
    if (participant.isLocal) {
      _micEnabled = !participant.isMuted;
    }
    _sortParticipants();
  }

  void _updateLocal({required bool micEnabled}) {
    final int index = _participants.indexWhere(
      (VoiceParticipant p) => p.isLocal,
    );
    if (index < 0) {
      return;
    }
    _participants[index] = _participants[index].copyWith(isMuted: !micEnabled);
    _sortParticipants();
  }

  void _applySpeakers(Set<String> identities) {
    _participants = <VoiceParticipant>[
      for (final VoiceParticipant participant in _participants)
        participant.copyWith(
          isSpeaking: identities.contains(participant.identity),
        ),
    ];
    _sortParticipants();
  }

  void _sortParticipants() {
    _participants.sort((VoiceParticipant a, VoiceParticipant b) {
      if (a.isLocal != b.isLocal) {
        return a.isLocal ? -1 : 1;
      }
      if (a.isSpeaking != b.isSpeaking) {
        return a.isSpeaking ? -1 : 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  }

  void _applyApiFailure(AppError error) {
    _failureKind = switch (error.code) {
      ContractErrorCodes.unauthorized ||
      ContractErrorCodes.expired ||
      ContractErrorCodes.forbidden =>
        VoiceFailureKind.authorization,
      _ => VoiceFailureKind.token,
    };
    _errorText = describeError(error);
    _phase = VoiceConnectionPhase.failed;
    if (isSessionExpired(error)) {
      _session.reportUnauthorized();
    }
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
      // 清理阶段的异常不改变失败分类。
    }
    _participants = <VoiceParticipant>[];
    _localIdentity = null;
    _micEnabled = false;
    _audioInputs = <VoiceAudioDevice>[];
    _audioOutputs = <VoiceAudioDevice>[];
    _selectedAudioInputId = null;
    _selectedAudioOutputId = null;
    _deviceLoadError = null;
    _screenSharing = false;
    _screenShareBusy = false;
    _localScreenShareTrack = null;
    _remoteScreenShares.clear();
    _remoteCameras.clear();
    _resetPttState();
  }

  void _resetPttState() {
    _pttHeld = false;
    _pttOpenedMic = false;
    _pttMicChanging = false;
  }

  void _resetRoomState() {
    _phase = VoiceConnectionPhase.idle;
    _failureKind = null;
    _errorText = null;
    _participants = <VoiceParticipant>[];
    _localIdentity = null;
    _roomName = null;
    _micEnabled = false;
    _canPublish = false;
    _canSubscribe = false;
    _screenSharing = false;
    _screenShareBusy = false;
    _localScreenShareTrack = null;
    _remoteScreenShares.clear();
    _remoteCameras.clear();
  }

  void _notify() {
    if (_disposed) {
      return;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_subscription?.cancel());
    _subscription = null;
    unawaited(_chatUpdates.close());
    unawaited(_gateway.dispose());
    super.dispose();
  }
}
