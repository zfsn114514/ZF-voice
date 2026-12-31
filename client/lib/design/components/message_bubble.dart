/// 聊天气泡（spec 2.6.2）。
library;

import 'package:material_ui/material_ui.dart';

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
    this.presence = ZFPresence.offline,
    this.onAttachmentTap,
  });

  final String senderName;
  final String body;
  final String timestamp;
  final bool own;
  final bool hasAttachment;
  final String? attachmentLabel;
  final ZFPresence presence;
  final VoidCallback? onAttachmentTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: ZFSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          ZFAvatar(name: senderName, presence: presence, radius: 16),
          const SizedBox(width: ZFSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Text(
                      senderName,
                      style: TextStyle(
                        fontSize: ZFText.caption,
                        color: p.textSecondary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: ZFSpacing.sm),
                    Text(timestamp, style: TextStyle(fontSize: 10, color: p.textSecondary)),
                  ],
                ),
                const SizedBox(height: 2),
                Container(
                  padding: const EdgeInsets.all(ZFSpacing.md),
                  decoration: BoxDecoration(
                    color: own ? accent.withValues(alpha: 0.18) : p.overlay,
                    borderRadius: BorderRadius.circular(ZFRadius.md),
                    border: Border.all(color: p.border),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (hasAttachment)
                        InkWell(
                          onTap: onAttachmentTap,
                          child: Row(
                            children: <Widget>[
                              const Icon(Icons.attachment, size: 14, color: ZFColors.muted),
                              const SizedBox(width: ZFSpacing.xs),
                              Text(
                                attachmentLabel ?? '附件',
                                style: TextStyle(fontSize: ZFText.caption, color: accent),
                              ),
                            ],
                          ),
                        ),
                      if (body.isNotEmpty)
                        Text(body, style: TextStyle(fontSize: ZFText.bodySm, color: p.textPrimary)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
