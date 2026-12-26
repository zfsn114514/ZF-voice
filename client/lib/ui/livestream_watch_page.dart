/// 直播观看页：以观众身份申请 viewer-token，仅订阅广播方音视频。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/livekit_voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_screen_view.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';
import 'package:zfvoice_client/state/voice_room_controller.dart';

class LivestreamWatchPage extends StatefulWidget {
  const LivestreamWatchPage({
    super.key,
    required this.session,
    required this.livestream,
    this.voiceGateway,
    this.voiceSettingsStore,
    this.heartbeatEnabled = true,
  });

  final AppSessionController session;
  final Livestream livestream;

  /// 语音网关工厂；测试注入内存替身，生产使用 LiveKit 适配器。
  final VoiceRoomGateway Function()? voiceGateway;

  /// 观看端只需要播放设置；测试可注入内存实现。
  final VoiceSettingsStore? voiceSettingsStore;

  /// 是否上报观看心跳（测试可关闭，避免后台计时器）。
  final bool heartbeatEnabled;

  @override
  State<LivestreamWatchPage> createState() => _LivestreamWatchPageState();
}

class _LivestreamWatchPageState extends State<LivestreamWatchPage> {
  late final VoiceRoomController _voice = VoiceRoomController(
    session: widget.session,
    gateway: (widget.voiceGateway ?? LiveKitVoiceGateway.new)(),
    settingsStore: widget.voiceSettingsStore ?? FileVoiceSettingsStore(),
  );

  late Livestream _livestream = widget.livestream;
  Timer? _heartbeatTimer;
  bool _heartbeatBusy = false;
  bool _muted = false;

  @override
  void initState() {
    super.initState();
    _voice.addListener(_onVoiceChanged);
    unawaited(_join());
  }

  @override
  void dispose() {
    _heartbeatTimer?.cancel();
    _voice.removeListener(_onVoiceChanged);
    unawaited(_voice.leave());
    _voice.dispose();
    super.dispose();
  }

  void _onVoiceChanged() {
    if (_voice.phase == VoiceConnectionPhase.connected) {
      _startHeartbeat();
    } else if (!_voice.phase.isInRoom) {
      _heartbeatTimer?.cancel();
      _heartbeatTimer = null;
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _join() async {
    await _voice.joinLivestream(_livestream.livestreamId);
  }

  /// 举报当前直播：理由必填，提交成功后由管理员审核。
  Future<void> _reportLivestream() async {
    final TextEditingController reason = TextEditingController();
    String? errorText;
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) =>
            AlertDialog(
          title: const Text('举报直播'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Text('请填写违规原因，管理员会据此审核处理。'),
              const SizedBox(height: 8),
              TextField(
                key: const Key('livestream-report-reason'),
                controller: reason,
                maxLines: 3,
                maxLength: Contract.maxReportReasonLength,
                decoration: InputDecoration(
                  hintText: '例如：画面含违规内容',
                  errorText: errorText,
                ),
              ),
            ],
          ),
          actions: <Widget>[
            TextButton(
              key: const Key('livestream-report-cancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('livestream-report-confirm'),
              onPressed: () {
                if (reason.text.trim().isEmpty) {
                  setDialogState(() => errorText = '请填写举报理由');
                  return;
                }
                Navigator.of(dialogContext).pop(true);
              },
              child: const Text('提交举报'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    final String value = reason.text.trim();
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    final Result<LivestreamReport> result =
        await widget.session.client.livestreams.report(
      _livestream.livestreamId,
      ReportLivestreamRequest(reason: value),
    );
    if (!mounted) {
      return;
    }
    result.when(
      success: (_) => messenger.showSnackBar(
        const SnackBar(content: Text('举报已提交，管理员会尽快处理')),
      ),
      failure: (AppError error) => messenger.showSnackBar(
        SnackBar(content: Text('举报失败：${describeError(error)}')),
      ),
    );
  }

  Future<void> _leaveAndClose() async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    await _voice.leave();
    if (mounted) {
      Navigator.of(context).maybePop();
    }
  }

  /// 每 30 秒上报一次观看心跳；失败静默，下一次继续。
  void _startHeartbeat() {
    if (!widget.heartbeatEnabled || _heartbeatTimer != null) {
      return;
    }
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      unawaited(_sendHeartbeat());
    });
    unawaited(_sendHeartbeat());
  }

  Future<void> _sendHeartbeat() async {
    if (_heartbeatBusy) {
      return;
    }
    _heartbeatBusy = true;
    try {
      final Result<LivestreamHeartbeatResult> result =
          await widget.session.client.livestreams.heartbeat(
        _livestream.livestreamId,
        request: LivestreamHeartbeatRequest(
          viewerCount: _voice.participants.length,
        ),
      );
      final LivestreamHeartbeatResult? value = result.valueOrNull;
      if (value != null && mounted) {
        setState(() {
          _livestream = _copyWithViewers(value.viewerCount);
        });
        if (value.nextHeartbeatSeconds > 0 &&
            value.nextHeartbeatSeconds != 30) {
          _heartbeatTimer?.cancel();
          _heartbeatTimer = Timer.periodic(
            Duration(seconds: value.nextHeartbeatSeconds),
            (_) => unawaited(_sendHeartbeat()),
          );
        }
      }
    } catch (_) {
      // 心跳失败不影响观看。
    } finally {
      _heartbeatBusy = false;
    }
  }

  Livestream _copyWithViewers(int viewerCount) {
    return Livestream(
      livestreamId: _livestream.livestreamId,
      serverId: _livestream.serverId,
      serverName: _livestream.serverName,
      channelId: _livestream.channelId,
      title: _livestream.title,
      coverUrl: _livestream.coverUrl,
      viewerCount: viewerCount,
      state: _livestream.state,
      startedAt: _livestream.startedAt,
      endedAt: _livestream.endedAt,
      createdAt: _livestream.createdAt,
      updatedAt: _livestream.updatedAt,
    );
  }

  void _toggleMute() {
    final bool next = !_muted;
    setState(() {
      _muted = next;
    });
    for (final VoiceParticipant participant in _voice.participants) {
      if (participant.isLocal) {
        continue;
      }
      unawaited(_voice.setParticipantVolume(
        participant.identity,
        next ? 0 : 1,
      ));
    }
  }

  /// 广播方画面：优先取最近一帧摄像头轨道。
  Object? get _videoTrack {
    final Map<String, Object> cameras = _voice.remoteCameras;
    if (cameras.isEmpty) {
      return null;
    }
    return cameras.values.last;
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool connected = _voice.phase == VoiceConnectionPhase.connected;
    final bool busy = _voice.phase.isBusy;
    return Scaffold(
      key: const Key('livestream-watch-page'),
      appBar: AppBar(
        title: Text(_livestream.title, overflow: TextOverflow.ellipsis),
        actions: <Widget>[
          IconButton(
            key: const Key('livestream-watch-report'),
            tooltip: '举报直播',
            onPressed: () => unawaited(_reportLivestream()),
            icon: const Icon(Icons.flag_outlined),
          ),
          IconButton(
            key: const Key('livestream-watch-mute'),
            tooltip: _muted ? '取消静音' : '静音',
            onPressed: connected ? _toggleMute : null,
            icon: Icon(_muted ? Icons.volume_off : Icons.volume_up),
          ),
          IconButton(
            key: const Key('livestream-watch-leave'),
            tooltip: '离开',
            onPressed: () => unawaited(_leaveAndClose()),
            icon: const Icon(Icons.logout),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          VoiceScreenView(
            key: const Key('livestream-watch-video'),
            track: _videoTrack,
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  _livestream.title,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              Chip(
                label: Text('观看 ${_livestream.viewerCount}'),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '${_livestream.serverName} · ${_livestream.state.wireValue}',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          if (_voice.errorText != null) ...<Widget>[
            Text(
              _voice.errorText!,
              key: const Key('livestream-watch-error'),
              style: TextStyle(color: theme.colorScheme.error),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('livestream-watch-retry'),
              onPressed: () => unawaited(_voice.retry()),
              icon: const Icon(Icons.refresh),
              label: const Text('重试'),
            ),
            const SizedBox(height: 8),
          ],
          Row(
            children: <Widget>[
              if (!connected && !busy)
                FilledButton.icon(
                  key: const Key('livestream-watch-join'),
                  onPressed: () => unawaited(_join()),
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('开始观看'),
                ),
              if (busy)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              if (busy) ...<Widget>[
                const SizedBox(width: 8),
                Text(
                  _voice.phase == VoiceConnectionPhase.requestingToken
                      ? '正在申请观看凭据…'
                      : '正在连接直播…',
                  key: const Key('livestream-watch-status'),
                ),
              ],
            ],
          ),
          if (connected) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              '观众模式：仅接收画面与声音，不会发布麦克风。',
              key: const Key('livestream-watch-viewer-note'),
              style: theme.textTheme.bodySmall,
            ),
          ],
        ],
      ),
    );
  }
}