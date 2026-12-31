/// 房间面板（FR-07 / AC-11~14）：连接状态、成员与音量、麦克风 / 闭麦 / 挂断、
/// 设备与采集处理、PTT 与门限、连接质量指示。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../design/components/avatar.dart';
import '../../design/components/basic.dart';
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
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: p.overlay,
              shape: BoxShape.circle,
              border: Border.all(color: p.border),
            ),
            child: Icon(icon, size: 28, color: p.textSecondary),
          ),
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
          const SizedBox(
            width: 28,
            height: 28,
            child: CircularProgressIndicator(strokeWidth: 3),
          ),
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
          Container(
            width: 60,
            height: 60,
            decoration: BoxDecoration(
              color: ZFColors.error.withValues(alpha: 0.14),
              shape: BoxShape.circle,
              border: Border.all(color: ZFColors.error.withValues(alpha: 0.4)),
            ),
            child: const Icon(Icons.error_outline, size: 28, color: ZFColors.error),
          ),
          const SizedBox(height: ZFSpacing.md),
          Text(room.errorText ?? '连接失败',
              style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm)),
          const SizedBox(height: ZFSpacing.md),
          ZFButton(label: '重试', icon: Icons.refresh, onPressed: room.retry),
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

  bool get _hasShare => room.screenShareEnabled || room.remoteShares.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, ZFSpacing.md, ZFSpacing.lg, ZFSpacing.sm),
            children: <Widget>[
              _RoomHeroCard(room: room),
              if (_hasShare) ...<Widget>[
                const SizedBox(height: ZFSpacing.md),
                _ShareStage(room: room),
              ],
              const SizedBox(height: ZFSpacing.lg),
              _SectionHeader(title: '成员', trailing: '${room.participants.length} 人在线'),
              const SizedBox(height: ZFSpacing.sm),
              _MemberGrid(room: room),
              const SizedBox(height: ZFSpacing.lg),
              _AudioSettingsCard(
                room: room,
                capturingKey: capturingKey,
                onCaptureKey: onCaptureKey,
              ),
            ],
          ),
        ),
        _ControlDock(room: room),
      ],
    );
  }
}

/// 房间主卡：频道名 + 大号在线数 + 语音 / 直播状态胶囊。
class _RoomHeroCard extends StatelessWidget {
  const _RoomHeroCard({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final List<VoiceParticipant> participants = room.participants;
    final int speaking = participants.where((VoiceParticipant e) => e.isSpeaking).length;
    VoiceParticipant? local;
    for (final VoiceParticipant e in participants) {
      if (e.isLocal) {
        local = e;
        break;
      }
    }
    final bool reconnecting = room.phase == VoiceConnectionPhase.reconnecting;
    final String quality = local?.quality.label ?? '网络状态未知';
    final bool sharing = room.screenShareEnabled || room.remoteShares.isNotEmpty;

    return ClipRRect(
      borderRadius: BorderRadius.circular(ZFRadius.lg),
      child: Container(
        padding: const EdgeInsets.all(ZFSpacing.lg),
        decoration: BoxDecoration(
          color: p.card,
          borderRadius: BorderRadius.circular(ZFRadius.lg),
          border: Border.all(color: p.border),
        ),
        child: Stack(
          children: <Widget>[
            Positioned(
              right: -38,
              top: -48,
              child: IgnorePointer(
                child: Container(
                  width: 150,
                  height: 150,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent.withValues(alpha: 0.10),
                  ),
                ),
              ),
            ),
            Positioned(
              right: 30,
              bottom: -58,
              child: IgnorePointer(
                child: Container(
                  width: 110,
                  height: 110,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent.withValues(alpha: 0.06),
                  ),
                ),
              ),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(ZFRadius.md),
                      ),
                      child: Icon(Icons.graphic_eq, size: 20, color: accent),
                    ),
                    const SizedBox(width: ZFSpacing.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            room.activeChannelId ?? '房间',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: ZFText.title,
                              fontWeight: FontWeight.w700,
                              color: p.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            quality,
                            style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: ZFSpacing.lg),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: <Widget>[
                    Text(
                      '${participants.length}',
                      style: TextStyle(
                        fontSize: 44,
                        height: 1.0,
                        letterSpacing: -1,
                        fontWeight: FontWeight.w700,
                        color: p.textPrimary,
                      ),
                    ),
                    const SizedBox(width: ZFSpacing.sm),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        '人在线',
                        style: TextStyle(fontSize: ZFText.bodySm, color: p.textSecondary),
                      ),
                    ),
                    const Spacer(),
                    if (speaking > 0)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.sm, vertical: 4),
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(ZFRadius.full),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Icon(Icons.graphic_eq, size: 13, color: accent),
                            const SizedBox(width: 4),
                            Text(
                              '$speaking 人说话',
                              style: TextStyle(
                                fontSize: ZFText.caption,
                                fontWeight: FontWeight.w600,
                                color: accent,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: ZFSpacing.md),
                Wrap(
                  spacing: ZFSpacing.sm,
                  runSpacing: ZFSpacing.xs,
                  children: <Widget>[
                    _StatusPill(
                      label: reconnecting ? '语音重连中' : '语音已连接',
                      color: reconnecting ? ZFColors.away : ZFColors.online,
                      dot: true,
                    ),
                    _StatusPill(
                      label: room.micEnabled ? '麦克风开' : '已静音',
                      color: room.micEnabled ? ZFColors.online : ZFColors.error,
                      icon: room.micEnabled ? Icons.mic : Icons.mic_off,
                    ),
                    if (room.deafened)
                      const _StatusPill(
                        label: '已静音输出',
                        color: ZFColors.error,
                        icon: Icons.volume_off,
                      ),
                    if (sharing)
                      const _StatusPill(
                        label: '屏幕共享中',
                        color: ZFColors.live,
                        icon: Icons.screen_share,
                      ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 状态胶囊（圆点或图标 + 文案）。
class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.label,
    required this.color,
    this.icon,
    this.dot = false,
  });

  final String label;
  final Color color;
  final IconData? icon;
  final bool dot;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.sm + 2, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(ZFRadius.full),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (dot)
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            )
          else if (icon != null)
            Icon(icon, size: 13, color: color),
          if (dot || icon != null) const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: ZFText.caption,
              fontWeight: FontWeight.w600,
              color: p.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, this.trailing});

  final String title;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Row(
      children: <Widget>[
        Text(
          title,
          style: TextStyle(
            fontSize: ZFText.bodySm,
            fontWeight: FontWeight.w600,
            color: p.textSecondary,
          ),
        ),
        const Spacer(),
        if (trailing != null)
          Text(trailing!, style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
      ],
    );
  }
}

class _ShareStage extends StatelessWidget {
  const _ShareStage({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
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
    return Container(
      padding: const EdgeInsets.all(ZFSpacing.md),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.lg),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Stack(
            alignment: Alignment.bottomRight,
            children: <Widget>[
              VoiceScreenView(track: track),
              Padding(
                padding: const EdgeInsets.all(ZFSpacing.sm),
                child: Tooltip(
                  message: '全屏',
                  child: Material(
                    color: Colors.black.withValues(alpha: 0.45),
                    shape: CircleBorder(
                      side: BorderSide(color: Colors.white.withValues(alpha: 0.14)),
                    ),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () => _openFullscreen(context, track, label),
                      child: const SizedBox(
                        width: 34,
                        height: 34,
                        child: Icon(Icons.fullscreen, size: 18, color: Colors.white),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: ZFSpacing.sm),
          Row(
            children: <Widget>[
              Icon(Icons.screen_share, size: 14, color: accent),
              const SizedBox(width: ZFSpacing.xs + 2),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.sm, vertical: 3),
                decoration: BoxDecoration(
                  color: p.overlay,
                  borderRadius: BorderRadius.circular(ZFRadius.full),
                ),
                child: Text(
                  room.shareQuality.label,
                  style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary),
                ),
              ),
            ],
          ),
        ],
      ),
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

class _MemberGrid extends StatelessWidget {
  const _MemberGrid({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final List<VoiceParticipant> participants = room.participants;
    if (participants.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: ZFSpacing.lg),
        child: ZFEmptyState(icon: Icons.person_outline, title: '房间内暂无成员'),
      );
    }
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double maxWidth = constraints.maxWidth;
        final int columns = maxWidth >= 720 ? 3 : (maxWidth >= 460 ? 2 : 1);
        const double gap = ZFSpacing.sm;
        final double tileWidth = ((maxWidth - gap * (columns - 1)) / columns).floorToDouble();
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: <Widget>[
            for (final VoiceParticipant member in participants)
              SizedBox(
                width: tileWidth,
                child: _MemberCard(room: room, member: member),
              ),
          ],
        );
      },
    );
  }
}

/// 成员卡片：头像 / 昵称 / 角色 / 静音 / 说话高亮 + 独占监听与音量。
class _MemberCard extends StatelessWidget {
  const _MemberCard({required this.room, required this.member});

  final RoomController room;
  final VoiceParticipant member;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final bool soloTarget = room.soloIdentity == member.identity;
    final bool speaking = member.isSpeaking;
    final String roleLabel = member.isLocal ? '我' : member.quality.label;
    return AnimatedContainer(
      duration: ZFMotion.standard,
      curve: ZFMotion.standardCurve,
      padding: const EdgeInsets.all(ZFSpacing.md),
      decoration: BoxDecoration(
        color: speaking ? accent.withValues(alpha: 0.12) : p.overlay,
        borderRadius: BorderRadius.circular(ZFRadius.md),
        border: Border.all(
          color: speaking ? accent.withValues(alpha: 0.75) : p.border,
          width: speaking ? 1.4 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              ZFAvatar(
                name: member.name,
                presence: speaking ? ZFPresence.online : null,
                radius: 18,
              ),
              const SizedBox(width: ZFSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            member.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: ZFText.bodySm + 1,
                              fontWeight: FontWeight.w600,
                              color: p.textPrimary,
                            ),
                          ),
                        ),
                        if (member.isMuted) ...<Widget>[
                          const SizedBox(width: ZFSpacing.xs),
                          const Icon(Icons.mic_off, size: 14, color: ZFColors.error),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Wrap(
                      spacing: ZFSpacing.xs,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            color: member.isLocal ? accent.withValues(alpha: 0.16) : p.card,
                            borderRadius: BorderRadius.circular(ZFRadius.full),
                            border: Border.all(
                              color: member.isLocal ? accent.withValues(alpha: 0.5) : p.border,
                            ),
                          ),
                          child: Text(
                            roleLabel,
                            style: TextStyle(
                              fontSize: 9,
                              color: member.isLocal ? accent : p.textSecondary,
                            ),
                          ),
                        ),
                        if (speaking)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: ZFColors.online.withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(ZFRadius.full),
                            ),
                            child: const Text(
                              '说话中',
                              style: TextStyle(
                                fontSize: 9,
                                fontWeight: FontWeight.w600,
                                color: ZFColors.online,
                              ),
                            ),
                          ),
                        if (member.isMuted)
                          Text(
                            '已静音',
                            style: TextStyle(fontSize: 9, color: ZFColors.error),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (!member.isLocal) ...<Widget>[
            const SizedBox(height: ZFSpacing.xs),
            Row(
              children: <Widget>[
                Tooltip(
                  message: soloTarget ? '取消独占监听' : '只听此人',
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => unawaited(room.toggleSoloListen(member.identity)),
                    child: Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: soloTarget ? accent.withValues(alpha: 0.18) : p.card,
                        border: Border.all(color: soloTarget ? accent : p.border),
                      ),
                      child: Icon(
                        Icons.hearing,
                        size: 15,
                        color: soloTarget ? accent : p.textSecondary,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: ZFSlider(
                    value: room.participantVolume(member.identity),
                    min: 0,
                    max: 2,
                    onChanged: (double v) =>
                        unawaited(room.setParticipantVolume(member.identity, v)),
                  ),
                ),
              ],
            ),
          ],
          if (member.audioLevel > 0.01 || member.isLocal) ...<Widget>[
            const SizedBox(height: ZFSpacing.xs),
            ZFMeter(level: member.audioLevel, height: 4),
          ],
        ],
      ),
    );
  }
}

/// 底部胶囊控制条：麦克风 / 扬声器 / 屏幕共享 / 离开。
class _ControlDock extends StatelessWidget {
  const _ControlDock({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, ZFSpacing.xs, ZFSpacing.lg, ZFSpacing.md),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: ZFSpacing.lg,
            vertical: ZFSpacing.sm,
          ),
          decoration: BoxDecoration(
            color: p.card,
            borderRadius: BorderRadius.circular(ZFRadius.full),
            border: Border.all(color: p.border),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: Colors.black.withValues(alpha: p.brightness == Brightness.dark ? 0.28 : 0.08),
                blurRadius: 20,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _CircleControl(
                icon: room.micEnabled ? Icons.mic : Icons.mic_off,
                label: room.micEnabled ? '麦克风' : '已静音',
                tooltip: room.micEnabled ? '闭麦' : '开麦',
                tone: room.micEnabled ? _ControlTone.active : _ControlTone.muted,
                onTap: () => unawaited(room.toggleMicrophone()),
              ),
              const SizedBox(width: ZFSpacing.lg),
              _CircleControl(
                icon: room.deafened ? Icons.volume_off : Icons.volume_up,
                label: room.deafened ? '已闭音' : '扬声器',
                tooltip: room.deafened ? '恢复输出' : '闭麦+静音',
                tone: room.deafened ? _ControlTone.muted : _ControlTone.active,
                onTap: () => unawaited(room.toggleDeafen()),
              ),
              const SizedBox(width: ZFSpacing.lg),
              _CircleControl(
                icon: room.screenShareEnabled ? Icons.stop_screen_share : Icons.screen_share,
                label: room.screenShareEnabled ? '停止共享' : '屏幕共享',
                tooltip: room.screenShareEnabled ? '停止共享' : '共享屏幕',
                tone: room.screenShareEnabled ? _ControlTone.active : _ControlTone.idle,
                onTap: room.supportsScreenShare
                    ? () => unawaited(room.toggleScreenShare())
                    : null,
              ),
              const SizedBox(width: ZFSpacing.lg),
              _CircleControl(
                icon: Icons.call_end,
                label: '离开',
                tooltip: '挂断',
                tone: _ControlTone.danger,
                onTap: () => unawaited(room.leave()),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _ControlTone { idle, active, muted, danger }

/// 圆形控制按钮：按压回弹 + 活跃主色 / 静音红 / 离开红。
class _CircleControl extends StatefulWidget {
  const _CircleControl({
    required this.icon,
    required this.label,
    required this.tooltip,
    this.tone = _ControlTone.idle,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final _ControlTone tone;
  final VoidCallback? onTap;

  @override
  State<_CircleControl> createState() => _CircleControlState();
}

class _CircleControlState extends State<_CircleControl> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final Color onAccent =
        accent.computeLuminance() > 0.5 ? const Color(0xFF101216) : Colors.white;
    final bool enabled = widget.onTap != null;

    final Color bg;
    final Color fg;
    final Color border;
    final Color labelColor;
    switch (widget.tone) {
      case _ControlTone.active:
        bg = accent;
        fg = onAccent;
        border = accent;
        labelColor = accent;
      case _ControlTone.muted:
        bg = ZFColors.error.withValues(alpha: 0.16);
        fg = ZFColors.error;
        border = ZFColors.error.withValues(alpha: 0.45);
        labelColor = ZFColors.error;
      case _ControlTone.danger:
        bg = ZFColors.error;
        fg = Colors.white;
        border = ZFColors.error;
        labelColor = ZFColors.error;
      case _ControlTone.idle:
        bg = p.overlay;
        fg = p.textPrimary;
        border = p.border;
        labelColor = p.textSecondary;
    }

    return Tooltip(
      message: widget.tooltip,
      child: Opacity(
        opacity: enabled ? 1 : 0.4,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            AnimatedScale(
              scale: _pressed && enabled ? 0.9 : 1,
              duration: ZFMotion.press,
              curve: ZFMotion.pressCurve,
              child: Material(
                color: bg,
                shape: CircleBorder(side: BorderSide(color: border)),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: widget.onTap,
                  onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
                  onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
                  onTapCancel: enabled ? () => setState(() => _pressed = false) : null,
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: Icon(widget.icon, size: 21, color: fg),
                  ),
                ),
              ),
            ),
            const SizedBox(height: ZFSpacing.xs + 2),
            Text(
              widget.label,
              style: TextStyle(
                fontSize: ZFText.caption,
                color: labelColor,
                fontWeight: widget.tone == _ControlTone.active || widget.tone == _ControlTone.danger
                    ? FontWeight.w600
                    : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 语音设置卡：共享档位、设备、采集处理、说话方式、提示音、门限与电平。
class _AudioSettingsCard extends StatelessWidget {
  const _AudioSettingsCard({
    required this.room,
    required this.capturingKey,
    required this.onCaptureKey,
  });

  final RoomController room;
  final bool capturingKey;
  final VoidCallback onCaptureKey;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Container(
      padding: const EdgeInsets.all(ZFSpacing.lg),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.lg),
        border: Border.all(color: p.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.tune, size: 16, color: p.textSecondary),
              const SizedBox(width: ZFSpacing.xs + 2),
              const Text(
                '语音设置',
                style: TextStyle(fontSize: ZFText.bodySm, fontWeight: FontWeight.w600),
              ),
            ],
          ),
          const SizedBox(height: ZFSpacing.md),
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
          const SizedBox(height: ZFSpacing.md),
          Row(
            children: <Widget>[
              Text('共享档位', style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
              const SizedBox(width: ZFSpacing.sm),
              Expanded(child: _ShareQualityDropdown(room: room)),
            ],
          ),
          const SizedBox(height: ZFSpacing.md),
          Wrap(
            spacing: ZFSpacing.lg,
            runSpacing: ZFSpacing.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              ZFToggle(
                label: '降噪',
                value: room.processing.noiseSuppression,
                onChanged: (bool v) => unawaited(room.setAudioProcessing(
                  room.processing.copyWith(noiseSuppression: v),
                )),
              ),
              ZFToggle(
                label: '回声消除',
                value: room.processing.echoCancellation,
                onChanged: (bool v) => unawaited(room.setAudioProcessing(
                  room.processing.copyWith(echoCancellation: v),
                )),
              ),
              ZFToggle(
                label: 'AGC',
                value: room.processing.autoGainControl,
                onChanged: (bool v) => unawaited(room.setAudioProcessing(
                  room.processing.copyWith(autoGainControl: v),
                )),
              ),
            ],
          ),
          const SizedBox(height: ZFSpacing.md),
          // 说话方式：语音激活 / 按键通话。
          Wrap(
            spacing: ZFSpacing.sm,
            runSpacing: ZFSpacing.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              _ModeChoice(
                label: '语音激活',
                selected: room.mode == VoiceActivationMode.voiceActivation,
                onTap: () => room.setMode(VoiceActivationMode.voiceActivation),
              ),
              _ModeChoice(
                label: '按键通话',
                selected: room.mode == VoiceActivationMode.pushToTalk,
                onTap: () => room.setMode(VoiceActivationMode.pushToTalk),
              ),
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
          const SizedBox(height: ZFSpacing.md),
          Wrap(
            spacing: ZFSpacing.lg,
            runSpacing: ZFSpacing.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              ZFToggle(
                label: '提示音',
                value: room.soundsEnabled,
                onChanged: (bool v) => unawaited(room.setSoundsEnabled(v)),
              ),
              ZFToggle(
                label: '自动回房',
                value: room.preference.enabled,
                onChanged: (bool v) => unawaited(room.setRejoinEnabled(v)),
              ),
            ],
          ),
          const SizedBox(height: ZFSpacing.sm),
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
              SizedBox(width: 80, child: ZFMeter(level: room.localLevel)),
            ],
          ),
          const Padding(
            padding: EdgeInsets.only(top: ZFSpacing.xs),
            child: Text(
              '注：当前保证麦克风声音上行；系统声音随屏幕共享上行取决于采集平台支持。',
              style: TextStyle(fontSize: ZFText.caption, color: ZFColors.muted),
            ),
          ),
        ],
      ),
    );
  }
}

class _ShareQualityDropdown extends StatelessWidget {
  const _ShareQualityDropdown({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md),
      decoration: BoxDecoration(
        color: p.overlay,
        borderRadius: BorderRadius.circular(ZFRadius.sm),
        border: Border.all(color: p.border),
      ),
      child: DropdownButton<VoiceScreenShareQuality>(
        value: room.shareQuality,
        isExpanded: true,
        isDense: true,
        dropdownColor: p.card,
        iconEnabledColor: p.textSecondary,
        underline: const SizedBox.shrink(),
        hint: Text('共享档位',
            style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
        style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary),
        items: <DropdownMenuItem<VoiceScreenShareQuality>>[
          for (final VoiceScreenShareQuality q in VoiceScreenShareQuality.values)
            DropdownMenuItem<VoiceScreenShareQuality>(
              value: q,
              child: Text('${q.label} · ${q.maxBitrate ~/ 1000} kbps',
                  style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary)),
            ),
        ],
        onChanged: (VoiceScreenShareQuality? q) {
          if (q != null) room.setShareQuality(q);
        },
      ),
    );
  }
}

/// 胶囊分段选项（说话方式）。
class _ModeChoice extends StatelessWidget {
  const _ModeChoice({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final BorderRadius radius = BorderRadius.circular(ZFRadius.full);
    return Material(
      color: selected ? accent.withValues(alpha: 0.16) : p.overlay,
      borderRadius: radius,
      child: InkWell(
        borderRadius: radius,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(color: selected ? accent : p.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: ZFText.caption,
              color: selected ? p.textPrimary : p.textSecondary,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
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
        const SizedBox(height: ZFSpacing.xs),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md),
          decoration: BoxDecoration(
            color: p.overlay,
            borderRadius: BorderRadius.circular(ZFRadius.sm),
            border: Border.all(color: p.border),
          ),
          child: DropdownButton<String>(
            value: devices.any((VoiceAudioDevice d) => d.id == selected) ? selected : null,
            isExpanded: true,
            isDense: true,
            dropdownColor: p.card,
            iconEnabledColor: p.textSecondary,
            underline: const SizedBox.shrink(),
            hint: Text('默认设备',
                style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
            style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary),
            items: <DropdownMenuItem<String>>[
              for (final VoiceAudioDevice d in devices)
                DropdownMenuItem<String>(
                  value: d.id,
                  child: Text(
                    d.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary),
                  ),
                ),
            ],
            onChanged: disabled ? null : (String? id) => id == null ? null : onChanged(id),
          ),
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
