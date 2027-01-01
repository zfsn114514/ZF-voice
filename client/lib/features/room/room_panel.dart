/// 房间面板（FR-07 / AC-11~14）：连接状态、成员与音量、麦克风 / 闭麦 / 挂断、
/// 设备与采集处理、PTT 与门限、连接质量指示。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../design/components/avatar.dart';
import '../../design/components/basic.dart';
import '../../design/components/panel.dart';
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

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      onKeyEvent: (FocusNode node, KeyEvent event) {
        return _room.handleKeyEvent(event)
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      },
      child: ListenableBuilder(
        listenable: _room,
        builder: (BuildContext context, _) {
          return switch (_room.phase) {
            VoiceConnectionPhase.idle => const _IdleVoiceStage(),
            VoiceConnectionPhase.requestingToken ||
            VoiceConnectionPhase.connecting => const _Connecting(),
            VoiceConnectionPhase.failed => _Failed(room: _room),
            VoiceConnectionPhase.connected ||
            VoiceConnectionPhase.reconnecting => _Connected(room: _room),
          };
        },
      ),
    );
  }
}

/// 闲置态引导：直接指向最近频道入口，而不是让用户去找「房间」页。
class _IdleVoiceStage extends StatelessWidget {
  const _IdleVoiceStage();

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final bool compact = MediaQuery.sizeOf(context).width < 900;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.12),
              shape: BoxShape.circle,
              border: Border.all(color: accent.withValues(alpha: 0.4)),
            ),
            child: Icon(Icons.headset_mic, size: 30, color: accent),
          ),
          const SizedBox(height: ZFSpacing.md),
          Text(
            '进入频道，即刻开麦',
            style: TextStyle(
              fontSize: ZFText.title,
              fontWeight: FontWeight.w600,
              color: p.textPrimary,
            ),
          ),
          const SizedBox(height: ZFSpacing.xs),
          Text(
            compact ? '点顶部频道胶囊选择频道' : '在左侧频道栏点选频道，或快速进入最近频道',
            style: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm),
          ),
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
          Text(
            '正在连接语音房间…',
            style: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm),
          ),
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
            child: const Icon(
              Icons.error_outline,
              size: 28,
              color: ZFColors.error,
            ),
          ),
          const SizedBox(height: ZFSpacing.md),
          Text(
            room.errorText ?? '连接失败',
            style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm),
          ),
          const SizedBox(height: ZFSpacing.md),
          ZFButton(label: '重试', icon: Icons.refresh, onPressed: room.retry),
        ],
      ),
    );
  }
}

class _Connected extends StatelessWidget {
  const _Connected({required this.room});

  final RoomController room;

  bool get _hasShare => room.screenShareEnabled || room.remoteShares.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _RoomStatusStrip(room: room),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
              ZFSpacing.lg,
              ZFSpacing.sm,
              ZFSpacing.lg,
              ZFSpacing.sm,
            ),
            children: <Widget>[
              if (_hasShare) ...<Widget>[
                _ShareStage(room: room),
                const SizedBox(height: ZFSpacing.md),
              ],
              _MemberGrid(room: room),
            ],
          ),
        ),
        _ControlDock(room: room),
      ],
    );
  }
}

/// 紧凑房间状态条：频道名、连接/网络、人数、说话状态——一屏内给足信息但不抢主舞台。
class _RoomStatusStrip extends StatelessWidget {
  const _RoomStatusStrip({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final List<VoiceParticipant> participants = room.participants;
    final int speaking = participants
        .where((VoiceParticipant e) => e.isSpeaking)
        .length;
    VoiceParticipant? local;
    for (final VoiceParticipant e in participants) {
      if (e.isLocal) {
        local = e;
        break;
      }
    }
    final bool reconnecting = room.phase == VoiceConnectionPhase.reconnecting;
    final bool sharing =
        room.screenShareEnabled || room.remoteShares.isNotEmpty;
    final String summary =
        '${participants.length} 人在线'
        '${speaking > 0 ? ' · $speaking 人说话' : ''}'
        ' · ${local?.quality.label ?? '网络未知'}';

    return Container(
      margin: const EdgeInsets.fromLTRB(
        ZFSpacing.lg,
        ZFSpacing.sm,
        ZFSpacing.lg,
        0,
      ),
      padding: const EdgeInsets.symmetric(
        horizontal: ZFSpacing.md,
        vertical: ZFSpacing.sm,
      ),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.md),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: reconnecting ? ZFColors.away : ZFColors.online,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: ZFSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  room.activeChannelId ?? '语音房间',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: ZFText.body,
                    fontWeight: FontWeight.w600,
                    color: p.textPrimary,
                  ),
                ),
                Text(
                  summary,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: ZFText.caption,
                    color: p.textSecondary,
                  ),
                ),
                if (room.connectionNotice != null &&
                    room.connectionNotice!.isNotEmpty)
                  Text(
                    room.connectionNotice!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: ZFText.caption,
                      color:
                          room.isLocalDirect ? ZFColors.online : ZFColors.away,
                    ),
                  ),
              ],
            ),
          ),
          if (room.deafened)
            Icon(Icons.volume_off, size: 16, color: ZFColors.error),
          if (sharing) ...<Widget>[
            const SizedBox(width: ZFSpacing.sm),
            Icon(Icons.screen_share, size: 16, color: ZFColors.live),
          ],
          if (!room.micEnabled) ...<Widget>[
            const SizedBox(width: ZFSpacing.sm),
            Icon(Icons.mic_off, size: 16, color: ZFColors.error),
          ] else if (speaking > 0) ...<Widget>[
            const SizedBox(width: ZFSpacing.sm),
            Icon(Icons.graphic_eq, size: 16, color: accent),
          ],
        ],
      ),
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
                      side: BorderSide(
                        color: Colors.white.withValues(alpha: 0.14),
                      ),
                    ),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () => _openFullscreen(context, track, label),
                      child: const SizedBox(
                        width: 34,
                        height: 34,
                        child: Icon(
                          Icons.fullscreen,
                          size: 18,
                          color: Colors.white,
                        ),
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
                  style: TextStyle(
                    fontSize: ZFText.caption,
                    color: p.textPrimary,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: ZFSpacing.sm,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: p.overlay,
                  borderRadius: BorderRadius.circular(ZFRadius.full),
                ),
                child: Text(
                  room.shareQuality.label,
                  style: TextStyle(
                    fontSize: ZFText.caption,
                    color: p.textSecondary,
                  ),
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
        final double tileWidth = ((maxWidth - gap * (columns - 1)) / columns)
            .floorToDouble();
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
                          const Icon(
                            Icons.mic_off,
                            size: 14,
                            color: ZFColors.error,
                          ),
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
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: member.isLocal
                                ? accent.withValues(alpha: 0.16)
                                : p.card,
                            borderRadius: BorderRadius.circular(ZFRadius.full),
                            border: Border.all(
                              color: member.isLocal
                                  ? accent.withValues(alpha: 0.5)
                                  : p.border,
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
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: ZFColors.online.withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(
                                ZFRadius.full,
                              ),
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
                            style: TextStyle(
                              fontSize: 9,
                              color: ZFColors.error,
                            ),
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
                    onTap: () =>
                        unawaited(room.toggleSoloListen(member.identity)),
                    child: Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: soloTarget
                            ? accent.withValues(alpha: 0.18)
                            : p.card,
                        border: Border.all(
                          color: soloTarget ? accent : p.border,
                        ),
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
                    onChanged: (double v) => unawaited(
                      room.setParticipantVolume(member.identity, v),
                    ),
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

/// 语音优先主控条：大号主说话键 + 扬声器 / 共享 / 低频设置 + 独立红色离开键。
/// 常驻在语音工作台底部，不随成员列表滚动；离开键与高频键拉开距离防误触。
class _ControlDock extends StatelessWidget {
  const _ControlDock({required this.room});

  final RoomController room;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final bool compact = MediaQuery.sizeOf(context).width < 600;
    final double primarySize = compact ? 64 : 60;
    final double secondarySize = 44;
    final String micLabel = room.mode == VoiceActivationMode.pushToTalk
        ? (room.micEnabled ? '开麦中' : '按键说')
        : (room.micEnabled ? '说话中' : '开麦');

    return Padding(
      padding: EdgeInsets.fromLTRB(
        ZFSpacing.md,
        ZFSpacing.xs,
        ZFSpacing.md,
        compact ? ZFSpacing.sm : ZFSpacing.md,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: compact ? ZFSpacing.sm : ZFSpacing.lg,
              vertical: ZFSpacing.sm,
            ),
            decoration: BoxDecoration(
              color: p.card,
              borderRadius: BorderRadius.circular(ZFRadius.full),
              border: Border.all(color: p.border),
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: Colors.black.withValues(
                    alpha: p.brightness == Brightness.dark ? 0.28 : 0.08,
                  ),
                  blurRadius: 20,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                _CircleControl(
                  icon: room.micEnabled ? Icons.mic : Icons.mic_off,
                  label: micLabel,
                  tooltip: room.micEnabled ? '闭麦' : '开麦',
                  tone: room.micEnabled
                      ? _ControlTone.active
                      : _ControlTone.muted,
                  size: primarySize,
                  onTap: () => unawaited(room.toggleMicrophone()),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    _CircleControl(
                      icon: room.deafened ? Icons.volume_off : Icons.volume_up,
                      label: room.deafened ? '闭音' : '扬声器',
                      tooltip: room.deafened ? '恢复输出' : '闭麦+静音',
                      tone: room.deafened
                          ? _ControlTone.muted
                          : _ControlTone.idle,
                      size: secondarySize,
                      onTap: () => unawaited(room.toggleDeafen()),
                    ),
                    SizedBox(width: compact ? ZFSpacing.sm : ZFSpacing.md),
                    _CircleControl(
                      icon: room.screenShareEnabled
                          ? Icons.stop_screen_share
                          : Icons.screen_share,
                      label: room.screenShareEnabled ? '停共享' : '共享',
                      tooltip: room.screenShareEnabled ? '停止共享' : '共享屏幕',
                      tone: room.screenShareEnabled
                          ? _ControlTone.active
                          : _ControlTone.idle,
                      size: secondarySize,
                      onTap: room.supportsScreenShare
                          ? () => unawaited(room.toggleScreenShare())
                          : null,
                    ),
                    SizedBox(width: compact ? ZFSpacing.sm : ZFSpacing.md),
                    _CircleControl(
                      icon: Icons.tune,
                      label: '设置',
                      tooltip: '语音设置',
                      tone: _ControlTone.idle,
                      size: secondarySize,
                      onTap: () => VoiceSettingsSheet.show(context, room: room),
                    ),
                  ],
                ),
                _CircleControl(
                  icon: Icons.call_end,
                  label: '离开',
                  tooltip: '挂断',
                  tone: _ControlTone.danger,
                  size: 48,
                  onTap: () => unawaited(room.leave()),
                ),
              ],
            ),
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
    this.size = 48,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final _ControlTone tone;
  final double size;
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
    final Color onAccent = accent.computeLuminance() > 0.5
        ? const Color(0xFF101216)
        : Colors.white;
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
                  onTapDown: enabled
                      ? (_) => setState(() => _pressed = true)
                      : null,
                  onTapUp: enabled
                      ? (_) => setState(() => _pressed = false)
                      : null,
                  onTapCancel: enabled
                      ? () => setState(() => _pressed = false)
                      : null,
                  child: SizedBox(
                    width: widget.size,
                    height: widget.size,
                    child: Icon(
                      widget.icon,
                      size: widget.size >= 56 ? 25 : 20,
                      color: fg,
                    ),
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
                fontWeight:
                    widget.tone == _ControlTone.active ||
                        widget.tone == _ControlTone.danger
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

/// 低频语音设置内容：设备、共享档位、采集处理、说话方式、提示音、门限与电平。
/// 从主控条的齿轮按钮以底部弹层打开，不占据语音主舞台。
class VoiceSettingsBody extends StatelessWidget {
  const VoiceSettingsBody({
    super.key,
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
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
            Text(
              '共享档位',
              style: TextStyle(
                fontSize: ZFText.caption,
                color: p.textSecondary,
              ),
            ),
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
              onChanged: (bool v) => unawaited(
                room.setAudioProcessing(
                  room.processing.copyWith(noiseSuppression: v),
                ),
              ),
            ),
            ZFToggle(
              label: '回声消除',
              value: room.processing.echoCancellation,
              onChanged: (bool v) => unawaited(
                room.setAudioProcessing(
                  room.processing.copyWith(echoCancellation: v),
                ),
              ),
            ),
            ZFToggle(
              label: 'AGC',
              value: room.processing.autoGainControl,
              onChanged: (bool v) => unawaited(
                room.setAudioProcessing(
                  room.processing.copyWith(autoGainControl: v),
                ),
              ),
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
    );
  }
}

/// 语音设置弹层：由主控条齿轮唤起，避免设置项挤占语音主舞台。
class VoiceSettingsSheet {
  static Future<void> show(
    BuildContext context, {
    required RoomController room,
  }) {
    return showZFSheet<void>(
      context: context,
      title: '语音设置',
      builder: (_) => _VoiceSettingsSheetBody(room: room),
    );
  }
}

class _VoiceSettingsSheetBody extends StatefulWidget {
  const _VoiceSettingsSheetBody({required this.room});

  final RoomController room;

  @override
  State<_VoiceSettingsSheetBody> createState() =>
      _VoiceSettingsSheetBodyState();
}

class _VoiceSettingsSheetBodyState extends State<_VoiceSettingsSheetBody> {
  bool _capturing = false;

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      onKeyEvent: (FocusNode node, KeyEvent event) {
        if (_capturing) {
          if (event is! KeyDownEvent) return KeyEventResult.handled;
          final LogicalKeyboardKey key = event.logicalKey;
          if (widget.room.isPttKeyAllowed(key)) {
            unawaited(widget.room.setPttKey(key));
            setState(() => _capturing = false);
          }
          return KeyEventResult.handled;
        }
        return widget.room.handleKeyEvent(event)
            ? KeyEventResult.handled
            : KeyEventResult.ignored;
      },
      child: ListenableBuilder(
        listenable: widget.room,
        builder: (BuildContext context, _) => VoiceSettingsBody(
          room: widget.room,
          capturingKey: _capturing,
          onCaptureKey: () => setState(() => _capturing = true),
        ),
      ),
    );
  }
}

/// 全局迷你语音条：切到聊天 / 直播 / 我的时仍可一键静音或回到语音页。
class VoiceMiniBar extends StatelessWidget {
  const VoiceMiniBar({
    super.key,
    required this.room,
    required this.onBackToVoice,
  });

  final RoomController room;
  final VoidCallback onBackToVoice;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    return Container(
      margin: const EdgeInsets.fromLTRB(
        ZFSpacing.md,
        ZFSpacing.sm,
        ZFSpacing.md,
        0,
      ),
      padding: const EdgeInsets.symmetric(
        horizontal: ZFSpacing.md,
        vertical: ZFSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.full),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: room.phase == VoiceConnectionPhase.reconnecting
                  ? ZFColors.away
                  : ZFColors.online,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: ZFSpacing.sm),
          Expanded(
            child: GestureDetector(
              onTap: onBackToVoice,
              child: Text(
                room.activeChannelId ?? '语音房间',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: ZFText.bodySm,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: room.micEnabled ? '闭麦' : '开麦',
            icon: Icon(
              room.micEnabled ? Icons.mic : Icons.mic_off,
              size: 18,
              color: room.micEnabled ? accent : ZFColors.error,
            ),
            onPressed: () => unawaited(room.toggleMicrophone()),
          ),
          IconButton(
            tooltip: room.deafened ? '恢复输出' : '闭麦+静音',
            icon: Icon(
              room.deafened ? Icons.volume_off : Icons.volume_up,
              size: 18,
              color: room.deafened ? ZFColors.error : p.textSecondary,
            ),
            onPressed: () => unawaited(room.toggleDeafen()),
          ),
          IconButton(
            tooltip: '返回语音',
            icon: Icon(Icons.graphic_eq, size: 18, color: accent),
            onPressed: onBackToVoice,
          ),
          IconButton(
            tooltip: '离开房间',
            icon: const Icon(Icons.call_end, size: 18, color: ZFColors.error),
            onPressed: () => unawaited(room.leave()),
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
        hint: Text(
          '共享档位',
          style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary),
        ),
        style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary),
        items: <DropdownMenuItem<VoiceScreenShareQuality>>[
          for (final VoiceScreenShareQuality q
              in VoiceScreenShareQuality.values)
            DropdownMenuItem<VoiceScreenShareQuality>(
              value: q,
              child: Text(
                '${q.label} · ${q.maxBitrate ~/ 1000} kbps',
                style: TextStyle(
                  fontSize: ZFText.caption,
                  color: p.textPrimary,
                ),
              ),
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
  const _ModeChoice({
    required this.label,
    required this.selected,
    required this.onTap,
  });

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
          padding: const EdgeInsets.symmetric(
            horizontal: ZFSpacing.md,
            vertical: 6,
          ),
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
        Text(
          label,
          style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary),
        ),
        const SizedBox(height: ZFSpacing.xs),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md),
          decoration: BoxDecoration(
            color: p.overlay,
            borderRadius: BorderRadius.circular(ZFRadius.sm),
            border: Border.all(color: p.border),
          ),
          child: DropdownButton<String>(
            value: devices.any((VoiceAudioDevice d) => d.id == selected)
                ? selected
                : null,
            isExpanded: true,
            isDense: true,
            dropdownColor: p.card,
            iconEnabledColor: p.textSecondary,
            underline: const SizedBox.shrink(),
            hint: Text(
              '默认设备',
              style: TextStyle(
                color: p.textSecondary,
                fontSize: ZFText.caption,
              ),
            ),
            style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary),
            items: <DropdownMenuItem<String>>[
              for (final VoiceAudioDevice d in devices)
                DropdownMenuItem<String>(
                  value: d.id,
                  child: Text(
                    d.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: ZFText.caption,
                      color: p.textPrimary,
                    ),
                  ),
                ),
            ],
            onChanged: disabled
                ? null
                : (String? id) => id == null ? null : onChanged(id),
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
