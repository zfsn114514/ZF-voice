/// 频道条目与成员条目（spec 2.6.2）。
library;

import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import '../tokens.dart';
import 'avatar.dart';
import 'basic.dart';

/// 频道条目：名称、在线人数、加密标记、未读徽章、选中态、未登录灰态。
class ZFChannelTile extends StatelessWidget {
  const ZFChannelTile({
    super.key,
    required this.name,
    this.onlineCount = 0,
    this.needPassword = false,
    this.unreadCount = 0,
    this.selected = false,
    this.enabled = true,
    this.live = false,
    this.onTap,
    this.trailing,
  });

  final String name;
  final int onlineCount;
  final bool needPassword;
  final int unreadCount;
  final bool selected;
  final bool enabled;
  final bool live;
  final VoidCallback? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final BorderRadius radius = BorderRadius.circular(ZFRadius.md);
    return Opacity(
      opacity: enabled ? 1 : 0.55,
      child: Material(
        color: selected ? accent.withValues(alpha: 0.14) : Colors.transparent,
        borderRadius: radius,
        child: InkWell(
          borderRadius: radius,
          hoverColor: p.overlay,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: ZFSpacing.md,
              vertical: ZFSpacing.sm,
            ),
            child: Row(
              children: <Widget>[
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: live
                        ? ZFColors.live.withValues(alpha: 0.16)
                        : p.overlay,
                    borderRadius: BorderRadius.circular(ZFRadius.sm),
                  ),
                  child: Icon(
                    live ? Icons.campaign : Icons.headset,
                    size: 18,
                    color: live
                        ? ZFColors.live
                        : (selected ? accent : p.textSecondary),
                  ),
                ),
                const SizedBox(width: ZFSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        name,
                        style: TextStyle(
                          fontSize: ZFText.bodySm + 1,
                          color: selected ? accent : p.textPrimary,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        '$onlineCount 人在线${needPassword ? ' · 私密' : ''}',
                        style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary),
                      ),
                    ],
                  ),
                ),
                if (needPassword)
                  Icon(Icons.lock, size: 14, color: p.textSecondary),
                if (unreadCount > 0) ZFBadge(count: unreadCount),
                if (trailing != null) trailing!,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 成员条目：头像、昵称、角色标签、禁言标记、说话高亮、可操作菜单。
class ZFMemberTile extends StatelessWidget {
  const ZFMemberTile({
    super.key,
    required this.name,
    this.roleLabel,
    this.muted = false,
    this.presence = ZFPresence.online,
    this.onTap,
    this.trailing,
  });

  final String name;
  final String? roleLabel;
  final bool muted;
  final ZFPresence presence;
  final VoidCallback? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final bool speaking = presence == ZFPresence.online;
    final BorderRadius radius = BorderRadius.circular(ZFRadius.md);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: speaking ? accent.withValues(alpha: 0.08) : p.card,
        borderRadius: radius,
        child: InkWell(
          onTap: onTap,
          borderRadius: radius,
          hoverColor: p.overlay,
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: ZFSpacing.md,
              vertical: ZFSpacing.sm,
            ),
            decoration: BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                color: speaking ? accent.withValues(alpha: 0.45) : p.border,
              ),
            ),
            child: Row(
              children: <Widget>[
                ZFAvatar(name: name, presence: presence, radius: 17),
                const SizedBox(width: ZFSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Flexible(
                            child: Text(
                              name,
                              style: TextStyle(
                                fontSize: ZFText.bodySm + 1,
                                fontWeight: FontWeight.w600,
                                color: p.textPrimary,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (roleLabel != null) ...[
                            const SizedBox(width: ZFSpacing.xs + 2),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: p.overlay,
                                borderRadius: BorderRadius.circular(ZFRadius.full),
                                border: Border.all(color: p.border),
                              ),
                              child: Text(
                                roleLabel!,
                                style: TextStyle(fontSize: 9, color: p.textSecondary),
                              ),
                            ),
                          ],
                          if (speaking) ...[
                            const SizedBox(width: ZFSpacing.xs),
                            Icon(Icons.graphic_eq, size: 13, color: accent),
                          ],
                        ],
                      ),
                      if (muted)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              const Icon(Icons.mic_off, size: 12, color: ZFColors.error),
                              const SizedBox(width: 3),
                              Text(
                                '已禁言',
                                style: TextStyle(fontSize: ZFText.caption, color: ZFColors.error),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                if (trailing != null) trailing!,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
