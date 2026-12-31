/// 聊天气泡（spec 2.6.2）：自绘气泡 + 头像 + 时间，自己 / 他人 / 系统三种样式。
///
/// 连续同一发送者的消息可通过 [sameAsPrevious] / [sameAsNext] 合并展示，
/// 相邻一侧的圆角收小，形成连续气泡观感。
library;

import 'package:material_ui/material_ui.dart';

import '../../core/byte_format.dart';
import '../theme.dart';
import '../tokens.dart';
import 'avatar.dart';

class ZFMessageBubble extends StatelessWidget {
  const ZFMessageBubble({
    super.key,
    required this.senderName,
    required this.body,
    required this.timestamp,
    this.own = false,
    this.hasAttachment = false,
    this.attachmentLabel,
    this.attachmentSize,
    this.attachmentBusy = false,
    this.presence = ZFPresence.offline,
    this.onAttachmentTap,
    this.system = false,
    this.sameAsPrevious = false,
    this.sameAsNext = false,
  });

  final String senderName;
  final String body;
  final String timestamp;
  final bool own;
  final bool hasAttachment;
  final String? attachmentLabel;

  /// 附件字节数；为空时不显示大小。
  final int? attachmentSize;

  /// 附件下载中状态（由页面传入，仅影响展示）。
  final bool attachmentBusy;
  final ZFPresence presence;
  final VoidCallback? onAttachmentTap;

  /// 系统消息：居中胶囊样式。
  final bool system;

  /// 与上一条为同一发送者（合并展示，隐藏头像/昵称/时间）。
  final bool sameAsPrevious;

  /// 与下一条为同一发送者（相邻圆角收小）。
  final bool sameAsNext;

  static const double _avatarRadius = 16;
  static const double _avatarSlot = _avatarRadius * 2 + ZFSpacing.sm;
  static const double _tightCorner = 6;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    if (system) return _buildSystem(context, p);

    final Color accent = Theme.of(context).colorScheme.primary;
    final Color bubbleBg = own ? accent.withValues(alpha: 0.20) : p.overlay;
    final Color bubbleBorder = own ? accent.withValues(alpha: 0.36) : p.border;
    final double round = ZFRadius.md;
    final BorderRadius radius = own
        ? BorderRadius.only(
            topLeft: Radius.circular(round),
            bottomLeft: Radius.circular(round),
            topRight: Radius.circular(sameAsPrevious ? _tightCorner : round),
            bottomRight: Radius.circular(sameAsNext ? _tightCorner : round),
          )
        : BorderRadius.only(
            topRight: Radius.circular(round),
            bottomRight: Radius.circular(round),
            topLeft: Radius.circular(sameAsPrevious ? _tightCorner : round),
            bottomLeft: Radius.circular(sameAsNext ? _tightCorner : round),
          );

    final Widget avatar = sameAsPrevious
        ? const SizedBox(width: _avatarSlot)
        : Padding(
            padding: EdgeInsets.only(right: own ? ZFSpacing.sm : 0),
            child: ZFAvatar(name: senderName, presence: presence, radius: _avatarRadius),
          );

    final Widget column = Expanded(
      child: Column(
        crossAxisAlignment: own ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: <Widget>[
          if (!sameAsPrevious) ...<Widget>[
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (own) ...<Widget>[
                  Text(timestamp, style: TextStyle(fontSize: 10, color: p.textSecondary)),
                  const SizedBox(width: ZFSpacing.sm),
                ],
                Flexible(
                  child: Text(
                    senderName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: ZFText.caption,
                      color: own ? accent : p.textSecondary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (!own) ...<Widget>[
                  const SizedBox(width: ZFSpacing.sm),
                  Text(timestamp, style: TextStyle(fontSize: 10, color: p.textSecondary)),
                ],
              ],
            ),
            const SizedBox(height: ZFSpacing.xs),
          ],
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: ZFSpacing.md,
              vertical: ZFSpacing.sm + 1,
            ),
            decoration: BoxDecoration(
              color: bubbleBg,
              borderRadius: radius,
              border: Border.all(color: bubbleBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                if (hasAttachment) _buildAttachment(context, p, accent),
                if (hasAttachment && body.isNotEmpty) const SizedBox(height: ZFSpacing.xs),
                if (body.isNotEmpty)
                  Text(
                    body,
                    style: TextStyle(
                      fontSize: ZFText.bodySm,
                      height: ZFText.lineHeight,
                      color: p.textPrimary,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );

    return Padding(
      padding: EdgeInsets.only(
        top: sameAsPrevious ? 2 : ZFSpacing.xs,
        bottom: sameAsNext ? 2 : ZFSpacing.xs,
      ),
      child: Row(
        mainAxisAlignment: own ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: own
            ? <Widget>[
                column,
                avatar,
              ]
            : <Widget>[
                avatar,
                const SizedBox(width: ZFSpacing.sm),
                column,
              ],
      ),
    );
  }

  Widget _buildAttachment(BuildContext context, ZFPalette p, Color accent) {
    final String? sizeText =
        attachmentSize != null && attachmentSize! > 0 ? formatBytes(attachmentSize!) : null;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onAttachmentTap,
        borderRadius: BorderRadius.circular(ZFRadius.sm),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: ZFSpacing.sm,
            vertical: ZFSpacing.xs + 2,
          ),
          decoration: BoxDecoration(
            color: p.card.withValues(alpha: 0.72),
            borderRadius: BorderRadius.circular(ZFRadius.sm),
            border: Border.all(color: p.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(ZFRadius.sm),
                ),
                child: Icon(Icons.attach_file, size: 15, color: accent),
              ),
              const SizedBox(width: ZFSpacing.sm),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      attachmentLabel ?? '附件',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: ZFText.caption,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      attachmentBusy ? '下载中…' : (sizeText ?? '点击下载'),
                      style: TextStyle(
                        fontSize: 10,
                        color: attachmentBusy ? accent : p.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: ZFSpacing.sm),
              if (attachmentBusy)
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2, color: accent),
                )
              else
                Icon(Icons.download_rounded, size: 16, color: accent),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSystem(BuildContext context, ZFPalette p) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: ZFSpacing.xs),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: ZFSpacing.md,
            vertical: ZFSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: p.overlay,
            borderRadius: BorderRadius.circular(ZFRadius.full),
            border: Border.all(color: p.border),
          ),
          child: Text(
            body,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary),
          ),
        ),
      ),
    );
  }
}
