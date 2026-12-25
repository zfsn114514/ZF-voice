/// 语音房间面板：连接状态、成员、麦克风开关与重试入口。
///
/// 只读取 [VoiceRoomController] 的状态并触发动作，不直接接触 LiveKit SDK。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_screen_view.dart';
import 'package:zfvoice_client/state/voice_room_controller.dart';

class VoiceRoomPanel extends StatelessWidget {
  const VoiceRoomPanel({
    super.key,
    required this.voice,
    required this.onJoin,
  });

  final VoiceRoomController voice;

  /// 使用频道页当前的密码输入加入语音频道。
  final VoidCallback onJoin;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.graphic_eq,
                    size: 20, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Text('语音房间', style: theme.textTheme.titleSmall),
                if (voice.roomName != null) ...<Widget>[
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      voice.roomName!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ] else
                  const Spacer(),
                const SizedBox(width: 8),
                _PhaseChip(phase: voice.phase),
              ],
            ),
            const SizedBox(height: 10),
            ..._body(context, theme),
          ],
        ),
      ),
    );
  }

  List<Widget> _body(BuildContext context, ThemeData theme) {
    switch (voice.phase) {
      case VoiceConnectionPhase.idle:
        return <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '加入后可与其他成员实时通话；麦克风默认关闭。',
                  style: theme.textTheme.bodySmall,
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                key: const Key('voice-join-button'),
                onPressed: voice.isJoining ? null : onJoin,
                icon: const Icon(Icons.headset_mic_outlined),
                label: const Text('加入语音'),
              ),
            ],
          ),
        ];
      case VoiceConnectionPhase.requestingToken:
      case VoiceConnectionPhase.connecting:
        return <Widget>[
          const LinearProgressIndicator(),
          const SizedBox(height: 8),
          Text(
            voice.phase == VoiceConnectionPhase.requestingToken
                ? '正在申请加入许可与语音凭据…'
                : '正在建立信令与媒体连接…',
            key: const Key('voice-phase-text'),
            style: theme.textTheme.bodySmall,
          ),
        ];
      case VoiceConnectionPhase.failed:
        return <Widget>[
          if (voice.errorText != null)
            Text(
              voice.errorText!,
              key: const Key('voice-error'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              FilledButton.icon(
                key: const Key('voice-retry-button'),
                onPressed: voice.isJoining ? null : () => _retry(voice),
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
              const SizedBox(width: 8),
              TextButton(
                key: const Key('voice-cancel-button'),
                onPressed: () => _leave(voice),
                child: const Text('取消'),
              ),
            ],
          ),
        ];
      case VoiceConnectionPhase.connected:
      case VoiceConnectionPhase.reconnecting:
        return <Widget>[
          if (voice.phase == VoiceConnectionPhase.reconnecting)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: theme.colorScheme.tertiaryContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '网络中断，正在自动重连…',
                key: const Key('voice-reconnecting-banner'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onTertiaryContainer,
                ),
              ),
            ),
          Text(
            '${voice.participants.length} 人在房间',
            key: const Key('voice-participant-count'),
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final VoiceParticipant participant in voice.participants)
                _ParticipantChip(
                  participant: participant,
                  volume: voice.participantVolume(participant.identity),
                  onVolumeTap: participant.isLocal
                      ? null
                      : () => _showParticipantVolume(
                            context,
                            participant,
                          ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (voice.errorText != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                voice.errorText!,
                key: const Key('voice-error'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          Row(
            children: <Widget>[
              FilledButton.tonalIcon(
                key: const Key('voice-mic-button'),
                onPressed: voice.micBusy
                    ? null
                    : (voice.canPublish || voice.micEnabled
                        ? () => _toggleMic(voice)
                        : null),
                icon: voice.micBusy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(voice.micEnabled ? Icons.mic : Icons.mic_off),
                label: Text(voice.micEnabled ? '关闭麦克风' : '打开麦克风'),
              ),
              const SizedBox(width: 8),
              TextButton.icon(
                key: const Key('voice-leave-button'),
                onPressed: () => _leave(voice),
                icon: const Icon(Icons.call_end),
                label: const Text('离开'),
              ),
              const Spacer(),
              if (!voice.canPublish)
                Tooltip(
                  message: '当前频道的语音凭据不允许发布麦克风',
                  child: Icon(
                    Icons.info_outline,
                    size: 16,
                    color: theme.colorScheme.outline,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          _AudioSettingsSection(voice: voice),
          const SizedBox(height: 4),
          _ScreenShareSection(voice: voice),
          const SizedBox(height: 4),
          Text(
            '仅 STUN + TCP 回退（不使用 TURN），部分受限网络可能无法连通。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.outline,
            ),
          ),
        ];
    }
  }

  void _retry(VoiceRoomController controller) {
    unawaited(controller.retry());
  }

  void _leave(VoiceRoomController controller) {
    unawaited(controller.leave());
  }

  void _toggleMic(VoiceRoomController controller) {
    unawaited(controller.toggleMicrophone());
  }

  Future<void> _showParticipantVolume(
    BuildContext context,
    VoiceParticipant participant,
  ) async {
    double value = voice.participantVolume(participant.identity);
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) {
            final ThemeData theme = Theme.of(context);
            return AlertDialog(
              title: Text('${participant.name} 的音量'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(
                        value == 0
                            ? Icons.volume_off
                            : (value < 1 ? Icons.volume_down : Icons.volume_up),
                        size: 18,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Text('${(value * 100).round()}%'),
                    ],
                  ),
                  Slider(
                    key: Key('voice-volume-slider-${participant.identity}'),
                    value: value,
                    min: 0,
                    max: 2,
                    divisions: 20,
                    label: '${(value * 100).round()}%',
                    onChanged: (double next) {
                      setState(() => value = next);
                    },
                    onChangeEnd: (double next) {
                      unawaited(voice.setParticipantVolume(
                        participant.identity,
                        next,
                      ));
                    },
                  ),
                  Wrap(
                    spacing: 8,
                    children: <Widget>[
                      TextButton(
                        onPressed: () {
                          setState(() => value = 0);
                          unawaited(voice.setParticipantVolume(
                            participant.identity,
                            0,
                          ));
                        },
                        child: const Text('静音'),
                      ),
                      TextButton(
                        onPressed: () {
                          setState(() => value = 1);
                          unawaited(voice.setParticipantVolume(
                            participant.identity,
                            1,
                          ));
                        },
                        child: const Text('100%'),
                      ),
                      TextButton(
                        onPressed: () {
                          setState(() => value = 2);
                          unawaited(voice.setParticipantVolume(
                            participant.identity,
                            2,
                          ));
                        },
                        child: const Text('200%'),
                      ),
                    ],
                  ),
                  Text(
                    '只影响本机播放，不改变其他成员听到的音量。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.outline,
                    ),
                  ),
                ],
              ),
              actions: <Widget>[
                TextButton(
                  key: const Key('voice-volume-close'),
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('完成'),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _PhaseChip extends StatelessWidget {
  const _PhaseChip({required this.phase});

  final VoiceConnectionPhase phase;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final (String text, Color background, Color foreground) = switch (phase) {
      VoiceConnectionPhase.idle => (
          '未连接',
          theme.colorScheme.surfaceContainerHighest,
          theme.colorScheme.onSurfaceVariant,
        ),
      VoiceConnectionPhase.requestingToken ||
      VoiceConnectionPhase.connecting =>
        (
          '连接中',
          theme.colorScheme.secondaryContainer,
          theme.colorScheme.onSecondaryContainer,
        ),
      VoiceConnectionPhase.connected => (
          '已连接',
          theme.colorScheme.primaryContainer,
          theme.colorScheme.onPrimaryContainer,
        ),
      VoiceConnectionPhase.reconnecting => (
          '重连中',
          theme.colorScheme.tertiaryContainer,
          theme.colorScheme.onTertiaryContainer,
        ),
      VoiceConnectionPhase.failed => (
          '失败',
          theme.colorScheme.errorContainer,
          theme.colorScheme.onErrorContainer,
        ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        key: const Key('voice-phase-chip'),
        style: theme.textTheme.labelSmall?.copyWith(color: foreground),
      ),
    );
  }
}

class _ScreenShareSection extends StatelessWidget {
  const _ScreenShareSection({required this.voice});

  final VoiceRoomController voice;

  String _displayName(String identity) {
    for (final VoiceParticipant participant in voice.participants) {
      if (participant.identity == identity) {
        return participant.name;
      }
    }
    return identity;
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Map<String, Object> remote = voice.remoteScreenShares;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(Icons.screen_share_outlined,
                size: 18, color: theme.colorScheme.primary),
            const SizedBox(width: 6),
            Text('屏幕共享', style: theme.textTheme.titleSmall),
            const Spacer(),
            if (voice.supportsScreenShare)
              FilledButton.tonalIcon(
                key: const Key('voice-screen-share-button'),
                onPressed: voice.screenShareBusy
                    ? null
                    : () => unawaited(
                          voice.setScreenShareEnabled(!voice.screenSharing),
                        ),
                icon: voice.screenShareBusy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(
                        voice.screenSharing
                            ? Icons.stop_screen_share
                            : Icons.screen_share,
                      ),
                label: Text(voice.screenSharing ? '停止共享' : '共享屏幕'),
              ),
          ],
        ),
        if (!voice.supportsScreenShare)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '当前平台暂不支持屏幕共享，桌面端可用。',
              key: const Key('voice-screen-share-unsupported'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.outline,
              ),
            ),
          )
        else ...<Widget>[
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Text('画质', style: theme.textTheme.bodySmall),
              DropdownButton<VoiceScreenShareQuality>(
                key: const Key('voice-screen-share-quality'),
                value: voice.screenShareQuality,
                isDense: true,
                onChanged: voice.screenSharing
                    ? null
                    : (VoiceScreenShareQuality? quality) {
                        if (quality != null) {
                          unawaited(voice.setScreenShareQuality(quality));
                        }
                      },
                items: <DropdownMenuItem<VoiceScreenShareQuality>>[
                  for (final VoiceScreenShareQuality quality
                      in VoiceScreenShareQuality.values)
                    DropdownMenuItem<VoiceScreenShareQuality>(
                      value: quality,
                      child: Text(quality.label),
                    ),
                ],
              ),
              if (voice.screenSharing)
                Text(
                  '共享中已锁定',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.outline,
                  ),
                ),
            ],
          ),
          if (voice.localScreenShareTrack != null) ...<Widget>[
            VoiceScreenView(
              key: const Key('voice-screen-share-local'),
              track: voice.localScreenShareTrack,
            ),
            const SizedBox(height: 4),
            Text('本机正在共享', style: theme.textTheme.bodySmall),
          ],
          for (final MapEntry<String, Object> entry in remote.entries) ...[
            const SizedBox(height: 8),
            Text(
              '${_displayName(entry.key)} 正在共享',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 4),
            VoiceScreenView(
              key: Key('voice-screen-share-remote-${entry.key}'),
              track: entry.value,
            ),
          ],
          if (voice.localScreenShareTrack == null && remote.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '暂无共享画面；只共享画面，不含系统音频。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _AudioSettingsSection extends StatefulWidget {
  const _AudioSettingsSection({required this.voice});

  final VoiceRoomController voice;

  @override
  State<_AudioSettingsSection> createState() => _AudioSettingsSectionState();
}

class _AudioSettingsSectionState extends State<_AudioSettingsSection> {
  bool _capturing = false;

  VoiceRoomController get _voice => widget.voice;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleKey);
    super.dispose();
  }

  bool _handleKey(KeyEvent event) {
    if (!mounted) {
      return false;
    }
    if (_capturing) {
      if (event is KeyDownEvent || event is KeyRepeatEvent) {
        if (event.logicalKey == LogicalKeyboardKey.escape) {
          setState(() => _capturing = false);
          return true;
        }
        if (_isModifierKey(event.logicalKey)) {
          return true;
        }
        unawaited(_voice.setPttKey(event.logicalKey));
        setState(() => _capturing = false);
        return true;
      }
      return false;
    }
    if (!_voice.pttEnabled) {
      return false;
    }
    if (event is! KeyDownEvent && event is! KeyUpEvent) {
      return false;
    }
    // 即使焦点已切到输入框或弹窗，松开按键也必须结束 PTT，避免麦克风常开。
    if (event is KeyUpEvent && _voice.pttHeld) {
      return _voice.handlePttKey(event.logicalKey, pressed: false);
    }
    if (!(ModalRoute.of(context)?.isCurrent ?? true) || _isTextFieldFocused()) {
      return false;
    }
    return _voice.handlePttKey(
      event.logicalKey,
      pressed: event is KeyDownEvent,
    );
  }

  bool _isTextFieldFocused() {
    final BuildContext? context = FocusManager.instance.primaryFocus?.context;
    if (context == null) {
      return false;
    }
    return context.widget is EditableText ||
        context.findAncestorStateOfType<EditableTextState>() != null;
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

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final VoiceRoomController voice = _voice;
    return ExpansionTile(
      key: const Key('voice-audio-settings'),
      tilePadding: const EdgeInsets.symmetric(horizontal: 4),
      childrenPadding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      leading: Icon(Icons.tune, size: 20, color: theme.colorScheme.primary),
      title: Text('音频设置', style: theme.textTheme.labelLarge),
      subtitle: Text(
        _inputSummary(),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall,
      ),
      children: <Widget>[
        if (voice.audioSettingsBusy)
          const LinearProgressIndicator(minHeight: 2)
        else
          const SizedBox(height: 2),
        const SizedBox(height: 6),
        if (voice.audioInputs.isEmpty)
          _emptyHint(context, '未发现可用麦克风，请检查系统权限后刷新')
        else
          _deviceDropdown(
            context,
            key: const Key('voice-input-select'),
            label: '麦克风',
            devices: voice.audioInputs,
            selectedId: voice.selectedAudioInputId,
            onChanged: voice.audioSettingsBusy
                ? null
                : (String id) => unawaited(voice.selectAudioInput(id)),
          ),
        const SizedBox(height: 8),
        if (!voice.supportsOutputSelection)
          _emptyHint(context, '当前平台不支持切换扬声器，使用系统默认输出')
        else if (voice.audioOutputs.isEmpty)
          _emptyHint(context, '未发现可用扬声器，请刷新设备')
        else
          _deviceDropdown(
            context,
            key: const Key('voice-output-select'),
            label: '扬声器',
            devices: voice.audioOutputs,
            selectedId: voice.selectedAudioOutputId,
            onChanged: voice.audioSettingsBusy
                ? null
                : (String id) => unawaited(voice.selectAudioOutput(id)),
          ),
        const SizedBox(height: 4),
        SwitchListTile(
          key: const Key('voice-sounds-enabled'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          value: voice.soundsEnabled,
          onChanged: (bool value) => unawaited(voice.setSoundsEnabled(value)),
          title: const Text('加入/离开提示音'),
          subtitle: const Text('仅本机播放，不进入语音轨道'),
        ),
        SwitchListTile(
          key: const Key('voice-ptt-enabled'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          value: voice.pttEnabled,
          onChanged: (bool value) => unawaited(voice.setPttEnabled(value)),
          title: const Text('按键通话（PTT）'),
          subtitle: const Text('按住快捷键说话，松开静音；需要硬件键盘与页面焦点'),
        ),
        ListTile(
          key: const Key('voice-ptt-key'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('PTT 快捷键'),
          subtitle: Text(
            _capturing
                ? '请按下要绑定的按键（Esc 取消）'
                : (voice.pttEnabled ? _keyLabel(voice.pttKey) : '启用 PTT 后可绑定'),
          ),
          trailing: TextButton(
            key: const Key('voice-ptt-rebind'),
            onPressed: voice.pttEnabled
                ? () => setState(() => _capturing = !_capturing)
                : null,
            child: Text(_capturing ? '取消' : '更改'),
          ),
        ),
        SwitchListTile(
          key: const Key('voice-noise-suppression'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          value: voice.processing.noiseSuppression,
          onChanged: voice.audioSettingsBusy
              ? null
              : (bool value) => _apply(
                    voice.processing.copyWith(noiseSuppression: value),
                  ),
          title: const Text('降噪'),
          subtitle: const Text('抑制持续背景噪声'),
        ),
        SwitchListTile(
          key: const Key('voice-echo-cancellation'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          value: voice.processing.echoCancellation,
          onChanged: voice.audioSettingsBusy
              ? null
              : (bool value) => _apply(
                    voice.processing.copyWith(echoCancellation: value),
                  ),
          title: const Text('回声消除'),
        ),
        SwitchListTile(
          key: const Key('voice-auto-gain'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          value: voice.processing.autoGainControl,
          onChanged: voice.audioSettingsBusy
              ? null
              : (bool value) => _apply(
                    voice.processing.copyWith(autoGainControl: value),
                  ),
          title: const Text('自动增益'),
        ),
        SwitchListTile(
          key: const Key('voice-high-pass'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          value: voice.processing.highPassFilter,
          onChanged: voice.audioSettingsBusy
              ? null
              : (bool value) => _apply(
                    voice.processing.copyWith(highPassFilter: value),
                  ),
          title: const Text('高通滤波（90 Hz）'),
        ),
        Row(
          children: <Widget>[
            TextButton.icon(
              key: const Key('voice-refresh-devices'),
              onPressed: voice.audioSettingsBusy
                  ? null
                  : () => unawaited(voice.loadAudioDevices()),
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('刷新设备'),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '处理项是否生效取决于系统与 WebRTC 支持；切换设备或开关会短暂重启采集。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  String _inputSummary() {
    final String? selected = _voice.selectedAudioInputId;
    if (selected == null) {
      return _voice.audioInputs.isEmpty ? '尚未枚举到麦克风' : '麦克风：系统默认';
    }
    for (final VoiceAudioDevice device in _voice.audioInputs) {
      if (device.id == selected) {
        return '麦克风：${device.displayName}';
      }
    }
    return '麦克风：系统默认';
  }

  static String _keyLabel(LogicalKeyboardKey? key) {
    if (key == null) {
      return '未设置';
    }
    final String label = key.keyLabel;
    return label.isEmpty ? (key.debugName ?? '按键') : label;
  }

  void _apply(VoiceAudioProcessingOptions options) {
    unawaited(_voice.setAudioProcessing(options));
  }

  Widget _deviceDropdown(
    BuildContext context, {
    required Key key,
    required String label,
    required List<VoiceAudioDevice> devices,
    required String? selectedId,
    required ValueChanged<String>? onChanged,
  }) {
    return DropdownButtonFormField<String>(
      key: key,
      value: selectedId,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
      hint: const Text('系统默认'),
      items: <DropdownMenuItem<String>>[
        for (final VoiceAudioDevice device in devices)
          DropdownMenuItem<String>(
            value: device.id,
            child: Text(
              device.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: onChanged == null
          ? null
          : (String? id) {
              if (id != null) {
                onChanged(id);
              }
            },
    );
  }

  Widget _emptyHint(BuildContext context, String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodySmall,
      ),
    );
  }
}

class _ParticipantChip extends StatelessWidget {
  const _ParticipantChip({
    required this.participant,
    required this.volume,
    this.onVolumeTap,
  });

  final VoiceParticipant participant;
  final double volume;
  final VoidCallback? onVolumeTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool degraded = participant.quality == VoiceConnectionQuality.poor ||
        participant.quality == VoiceConnectionQuality.lost;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: participant.isLocal
            ? theme.colorScheme.primaryContainer
            : theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(999),
        border: participant.isSpeaking
            ? Border.all(color: theme.colorScheme.primary, width: 1.6)
            : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            participant.isMuted ? Icons.mic_off : Icons.mic,
            size: 14,
            color: participant.isMuted
                ? theme.colorScheme.outline
                : theme.colorScheme.primary,
          ),
          const SizedBox(width: 6),
          Text(
            participant.isLocal ? '${participant.name}（我）' : participant.name,
            style: theme.textTheme.labelMedium,
          ),
          if (onVolumeTap != null) ...<Widget>[
            const SizedBox(width: 2),
            IconButton(
              key: Key('voice-volume-${participant.identity}'),
              onPressed: onVolumeTap,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              padding: EdgeInsets.zero,
              tooltip: '调整 ${participant.name} 的音量',
              icon: Icon(
                volume == 0
                    ? Icons.volume_off
                    : (volume < 1 ? Icons.volume_down : Icons.volume_up),
                size: 14,
                color: volume == 0
                    ? theme.colorScheme.outline
                    : theme.colorScheme.primary,
              ),
            ),
          ],
          if (participant.isSpeaking) ...<Widget>[
            const SizedBox(width: 4),
            Icon(
              Icons.graphic_eq,
              size: 14,
              color: theme.colorScheme.primary,
            ),
          ],
          if (degraded) ...<Widget>[
            const SizedBox(width: 4),
            Tooltip(
              message: participant.quality.label,
              child: Icon(
                participant.quality == VoiceConnectionQuality.lost
                    ? Icons.wifi_off
                    : Icons.wifi_1_bar,
                size: 14,
                color: theme.colorScheme.error,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
