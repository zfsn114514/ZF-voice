/// 房间面板（FR-07 / AC-11~14）：连接状态、成员与音量、麦克风 / 闭麦 / 挂断、
/// 设备与采集处理、PTT 与门限、连接质量指示。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../design/components/avatar.dart';
import '../../design/components/basic.dart';
import '../../design/components/tiles.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../voice/voice_models.dart';
import '../voice/voice_screen_view.dart';
import 'room_controller.dart';
import 'voice_gate.dart';

class RoomPanel extends StatefulWidget {
  const RoomPanel({super.key, required this.room});

  final RoomController room;

  @override
  State<RoomPanel> createState() => _RoomPanelState();
}

class _RoomPanelState extends State<RoomPanel> {
  RoomController get _room => widget.room;

  /// 正在等待下一次按键作为 PTT 绑定键。
  bool _capturingKey = false;

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      onKeyEvent: (FocusNode node, KeyEvent event) {
        if (_capturingKey) {
          if (event is! KeyDownEvent) return KeyEventResult.handled;
          final LogicalKeyboardKey key = event.logicalKey;
          if (_room.isPttKeyAllowed(key)) {
            unawaited(_room.setPttKey(key));
            setState(() => _capturingKey = false);
          }
          return KeyEventResult.handled;
        }
        return _room.handleKeyEvent(event)
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      },
      child: ListenableBuilder(
        listenable: _room,
        builder: (BuildContext context, _) {
          return switch (_room.phase) {
            VoiceConnectionPhase.idle => _Placeholder(
                icon: Icons.headset_mic,
                text: '选择左侧频道进入语音房间',
              ),
            VoiceConnectionPhase.requestingToken ||
            VoiceConnectionPhase.connecting =>
              const _Connecting(),
            VoiceConnectionPhase.failed => _Failed(room: _room),
            VoiceConnectionPhase.connected ||
            VoiceConnectionPhase.reconnecting =>
              _Connected(room: _room, capturingKey: _capturingKey, onCaptureKey: _beginCaptureKey),
          };
        },
      ),
    );
  }

  void _beginCaptureKey() {
    setState(() => _capturingKey = true);
  }
}

class _Placeholder extends StatelessWidget {
  const _Placeholder({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 40, color: p.textSecondary),
          const SizedBox(height: ZFSpacing.md),
          Text(text, style: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm)),
        ],
      ),
    );
  }
}

class _Connecting extends StatelessWidget {
  const _Connecting();

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const CircularProgressIndicator(),
          const SizedBox(height: ZFSpacing.md),
          Text('正在连接语音房间…', style: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm)),
        ],
      ),
    );
  }
}

class _Failed extends StatelessWidget {
  const _Failed({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.error_outline, size: 36, color: ZFColors.error),
          const SizedBox(height: ZFSpacing.md),
          Text(room.errorText ?? '连接失败',
              style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm)),
          const SizedBox(height: ZFSpacing.md),
          ZFButton(label: '重试', onPressed: room.retry),
        ],
      ),
    );
  }
}

class _Connected extends StatelessWidget {
  const _Connected({
    required this.room,
    required this.capturingKey,
    required this.onCaptureKey,
  });

  final RoomController room;
  final bool capturingKey;
  final VoidCallback onCaptureKey;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(ZFSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _StatusRow(room: room),
          const SizedBox(height: ZFSpacing.md),
          _ShareStage(room: room),
          const SizedBox(height: ZFSpacing.md),
          Expanded(child: _MemberList(room: room)),
          const SizedBox(height: ZFSpacing.md),
          _Controls(room: room, capturingKey: capturingKey, onCaptureKey: onCaptureKey),
        ],
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    VoiceParticipant? local;
    for (final VoiceParticipant e in room.participants) {
      if (e.isLocal) {
        local = e;
        break;
      }
    }
    final String quality = local?.quality.label ?? '网络状态未知';
    return Row(
      children: <Widget>[
        Icon(Icons.room, size: 18, color: p.textSecondary),
        const SizedBox(width: ZFSpacing.sm),
        Expanded(
          child: Text(
            room.activeChannelId ?? '房间',
            style: TextStyle(color: p.textPrimary, fontSize: ZFText.body, fontWeight: FontWeight.w600),
          ),
        ),
        Text(quality, style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
      ],
    );
  }
}

class _ShareStage extends StatelessWidget {
  const _ShareStage({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final Map<String, Object?> remote = room.remoteShares;
    final Object? track = room.screenShareEnabled
        ? room.localShareTrack
        : (remote.isEmpty ? null : remote.values.first);
    if (track == null && !room.screenShareEnabled && remote.isEmpty) {
      return const SizedBox.shrink();
    }
    final String label = room.screenShareEnabled
        ? '正在共享本机屏幕'
        : '${remote.keys.first} 正在共享屏幕';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Stack(
          alignment: Alignment.bottomRight,
          children: <Widget>[
            VoiceScreenView(track: track),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                IconButton(
                  tooltip: '全屏',
                  onPressed: () => _openFullscreen(context, track, label),
                  icon: const Icon(Icons.fullscreen, size: 18, color: Colors.white),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: ZFSpacing.xs),
        Row(
          children: <Widget>[
            Expanded(child: Text(label, style: const TextStyle(fontSize: ZFText.caption))),
            Text(room.shareQuality.label,
                style: TextStyle(fontSize: ZFText.caption, color: ZFPaletteExtension.of(context).palette.textSecondary)),
          ],
        ),
      ],
    );
  }

  void _openFullscreen(BuildContext context, Object? track, String label) {
    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          title: Text(label, style: const TextStyle(fontSize: ZFText.bodySm)),
          actions: <Widget>[
            IconButton(
              tooltip: '关闭',
              onPressed: () => Navigator.of(dialogContext).pop(),
              icon: const Icon(Icons.close),
            ),
          ],
        ),
        body: Center(child: VoiceScreenView(track: track)),
      ),
    );
  }
}

class _MemberList extends StatelessWidget {
  const _MemberList({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final List<VoiceParticipant> participants = room.participants;
    if (participants.isEmpty) {
      return const ZFEmptyState(icon: Icons.person_outline, title: '房间内暂无成员');
    }
    return ListView.builder(
      itemCount: participants.length,
      itemBuilder: (BuildContext context, int index) {
        final VoiceParticipant member = participants[index];
        final bool soloTarget = room.soloIdentity == member.identity;
        return ZFMemberTile(
          name: member.name,
          muted: member.isMuted,
          presence: member.isSpeaking ? ZFPresence.online : ZFPresence.away,
          roleLabel: member.isLocal ? '我' : member.quality.label,
          trailing: member.isLocal
              ? null
              : SizedBox(
                  width: 150,
                  child: Row(
                    children: <Widget>[
                      IconButton(
                        tooltip: soloTarget ? '取消独占监听' : '只听此人',
                        icon: Icon(
                          Icons.hearing,
                          size: 18,
                          color: soloTarget ? Theme.of(context).colorScheme.primary : null,
                        ),
                        onPressed: () => room.toggleSoloListen(member.identity),
                      ),
                      Expanded(
                        child: ZFSlider(
                          value: room.participantVolume(member.identity),
                          min: 0,
                          max: 2,
                          onChanged: (double v) => room.setParticipantVolume(member.identity, v),
                        ),
                      ),
                    ],
                  ),
                ),
        );
      },
    );
  }
}

class _Controls extends StatelessWidget {
  const _Controls({
    required this.room,
    required this.capturingKey,
    required this.onCaptureKey,
  });

  final RoomController room;
  final bool capturingKey;
  final VoidCallback onCaptureKey;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            ZFButton(
              label: room.micEnabled ? '闭麦' : '开麦',
              icon: room.micEnabled ? Icons.mic_off : Icons.mic,
              variant: room.micEnabled ? ZFButtonVariant.subtle : ZFButtonVariant.primary,
              onPressed: room.toggleMicrophone,
            ),
            const SizedBox(width: ZFSpacing.sm),
            ZFButton(
              label: room.deafened ? '恢复输出' : '闭麦+静音',
              icon: room.deafened ? Icons.volume_off : Icons.volume_up,
              variant: ZFButtonVariant.subtle,
              onPressed: room.toggleDeafen,
            ),
            const SizedBox(width: ZFSpacing.sm),
            ZFButton(
              label: '挂断',
              icon: Icons.call_end,
              variant: ZFButtonVariant.danger,
              onPressed: room.leave,
            ),
          ],
        ),
        const SizedBox(height: ZFSpacing.sm),
        Row(
          children: <Widget>[
            ZFButton(
              label: room.screenShareEnabled ? '停止共享' : '共享屏幕',
              icon: room.screenShareEnabled ? Icons.stop_screen_share : Icons.screen_share,
              variant: room.screenShareEnabled ? ZFButtonVariant.subtle : ZFButtonVariant.primary,
              onPressed: room.supportsScreenShare ? room.toggleScreenShare : null,
            ),
            const SizedBox(width: ZFSpacing.sm),
            Expanded(
              child: _ShareQualityDropdown(room: room),
            ),
          ],
        ),
        const Padding(
          padding: EdgeInsets.only(top: ZFSpacing.xs),
          child: Text('注：当前保证麦克风声音上行；系统声音随屏幕共享上行取决于采集平台支持。',
              style: TextStyle(fontSize: ZFText.caption, color: ZFColors.muted)),
        ),
        const SizedBox(height: ZFSpacing.sm),
        Row(
          children: <Widget>[
            Expanded(
              child: _DeviceDropdown(
                label: '麦克风',
                devices: room.audioInputs,
                selected: room.selectedAudioInputId,
                onChanged: room.selectAudioInput,
              ),
            ),
            const SizedBox(width: ZFSpacing.sm),
            Expanded(
              child: _DeviceDropdown(
                label: '扬声器',
                devices: room.audioOutputs,
                selected: room.selectedAudioOutputId,
                onChanged: room.selectAudioOutput,
                disabled: !room.supportsOutputSelection,
              ),
            ),
          ],
        ),
        const SizedBox(height: ZFSpacing.sm),
        Row(
          children: <Widget>[
            ZFToggle(
              label: '降噪',
              value: room.processing.noiseSuppression,
              onChanged: (bool v) => room.setAudioProcessing(
                room.processing.copyWith(noiseSuppression: v),
              ),
            ),
            const SizedBox(width: ZFSpacing.lg),
            ZFToggle(
              label: '回声消除',
              value: room.processing.echoCancellation,
              onChanged: (bool v) => room.setAudioProcessing(
                room.processing.copyWith(echoCancellation: v),
              ),
            ),
            const SizedBox(width: ZFSpacing.lg),
            ZFToggle(
              label: 'AGC',
              value: room.processing.autoGainControl,
              onChanged: (bool v) => room.setAudioProcessing(
                room.processing.copyWith(autoGainControl: v),
              ),
            ),
          ],
        ),
        const SizedBox(height: ZFSpacing.sm),
        // 说话方式：语音激活 / 按键通话。
        Row(
          children: <Widget>[
            _ModeChoice(
              label: '语音激活',
              selected: room.mode == VoiceActivationMode.voiceActivation,
              onTap: () => room.setMode(VoiceActivationMode.voiceActivation),
            ),
            const SizedBox(width: ZFSpacing.sm),
            _ModeChoice(
              label: '按键通话',
              selected: room.mode == VoiceActivationMode.pushToTalk,
              onTap: () => room.setMode(VoiceActivationMode.pushToTalk),
            ),
            const Spacer(),
            if (room.mode == VoiceActivationMode.pushToTalk)
              ZFButton(
                label: capturingKey
                    ? '按一个按键…'
                    : '按键: ${room.pttKey?.keyLabel ?? 'F8'}',
                variant: ZFButtonVariant.subtle,
                onPressed: onCaptureKey,
              ),
          ],
        ),
        const SizedBox(height: ZFSpacing.sm),
        Row(
          children: <Widget>[
            ZFToggle(
              label: '提示音',
              value: room.soundsEnabled,
              onChanged: room.setSoundsEnabled,
            ),
            const SizedBox(width: ZFSpacing.lg),
            ZFToggle(
              label: '自动回房',
              value: room.preference.enabled,
              onChanged: room.setRejoinEnabled,
            ),
          ],
        ),
        Row(
          children: <Widget>[
            Expanded(
              child: ZFSlider(
                label: '噪声门限',
                value: room.noiseGateThreshold,
                onChanged: room.setNoiseGateThreshold,
              ),
            ),
            const SizedBox(width: ZFSpacing.sm),
            ZFMeter(level: room.localLevel),
          ],
        ),
      ],
    );
  }
}

class _ShareQualityDropdown extends StatelessWidget {
  const _ShareQualityDropdown({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    return DropdownButton<VoiceScreenShareQuality>(
      value: room.shareQuality,
      isExpanded: true,
      underline: const SizedBox.shrink(),
      hint: const Text('共享档位', style: TextStyle(fontSize: ZFText.caption)),
      items: <DropdownMenuItem<VoiceScreenShareQuality>>[
        for (final VoiceScreenShareQuality q in VoiceScreenShareQuality.values)
          DropdownMenuItem<VoiceScreenShareQuality>(
            value: q,
            child: Text('${q.label} · ${q.maxBitrate ~/ 1000} kbps',
                style: const TextStyle(fontSize: ZFText.caption)),
          ),
      ],
      onChanged: (VoiceScreenShareQuality? q) {
        if (q != null) room.setShareQuality(q);
      },
    );
  }
}

class _ModeChoice extends StatelessWidget {
  const _ModeChoice({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return ChoiceChip(
      label: Text(label, style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary)),
      selected: selected,
      onSelected: (_) => onTap(),
      labelStyle: TextStyle(fontSize: ZFText.caption, color: p.textPrimary),
    );
  }
}

class _DeviceDropdown extends StatelessWidget {
  const _DeviceDropdown({
    required this.label,
    required this.devices,
    required this.selected,
    required this.onChanged,
    this.disabled = false,
  });

  final String label;
  final List<VoiceAudioDevice> devices;
  final String? selected;
  final ValueChanged<String> onChanged;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(label, style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
        DropdownButton<String>(
          value: devices.any((VoiceAudioDevice d) => d.id == selected) ? selected : null,
          isExpanded: true,
          underline: const SizedBox.shrink(),
          hint: Text('默认设备', style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
          items: <DropdownMenuItem<String>>[
            for (final VoiceAudioDevice d in devices)
              DropdownMenuItem<String>(value: d.id, child: Text(d.displayName, style: const TextStyle(fontSize: ZFText.caption))),
          ],
          onChanged: disabled ? null : (String? id) => id == null ? null : onChanged(id),
        ),
      ],
    );
  }
}

/// PTT 按键捕获（供外壳层挂接）。
extension PttKeyBinding on RoomController {
  bool handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyUpEvent) return false;
    return handlePttKey(event.logicalKey, pressed: event is KeyDownEvent);
  }
}
