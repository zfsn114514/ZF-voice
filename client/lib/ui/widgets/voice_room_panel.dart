/// 语音房间面板：连接状态、成员、麦克风开关与重试入口。
///
/// 只读取 [VoiceRoomController] 的状态并触发动作，不直接接触 LiveKit SDK。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/features/voice/voice_models.dart';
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
                Icon(Icons.graphic_eq, size: 20, color: theme.colorScheme.primary),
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
                _ParticipantChip(participant: participant),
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

class _ParticipantChip extends StatelessWidget {
  const _ParticipantChip({required this.participant});

  final VoiceParticipant participant;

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