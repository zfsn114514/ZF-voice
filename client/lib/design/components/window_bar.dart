/// 自绘标题栏（spec 2.6.3 / 任务 13）：拖动区域 + 标题 + 窗口按钮。
///
/// 窗口管理器（window_manager）调用由外壳注入，本组件只负责手势与外观，
/// 便于单元测试在无原生窗口环境下渲染。
library;

import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import '../tokens.dart';

class ZFWindowBar extends StatelessWidget {
  const ZFWindowBar({
    super.key,
    required this.title,
    this.onDrag,
    this.onMinimize,
    this.onClose,
    this.onDoubleClick,
    this.trailing = const <Widget>[],
  });

  final String title;
  final VoidCallback? onDrag;
  final VoidCallback? onMinimize;
  final VoidCallback? onClose;
  final VoidCallback? onDoubleClick;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onPanStart: (_) => onDrag?.call(),
      onDoubleTap: onDoubleClick,
      child: Container(
        height: 36,
        padding: const EdgeInsets.only(left: ZFSpacing.md, right: ZFSpacing.sm),
        child: Row(
          children: <Widget>[
            Icon(Icons.graphic_eq, size: 17, color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: ZFSpacing.sm),
            Text(
              title,
              style: TextStyle(
                fontSize: ZFText.bodySm,
                fontWeight: FontWeight.w600,
                color: p.textPrimary,
              ),
            ),
            const Spacer(),
            ...trailing,
            const SizedBox(width: ZFSpacing.sm),
            _BarButton(icon: Icons.minimize, onTap: onMinimize),
            const SizedBox(width: 2),
            _BarButton(icon: Icons.close, onTap: onClose, danger: true),
          ],
        ),
      ),
    );
  }
}

class _BarButton extends StatelessWidget {
  const _BarButton({required this.icon, this.onTap, this.danger = false});

  final IconData icon;
  final VoidCallback? onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Tooltip(
      message: danger ? '关闭' : '最小化',
      child: InkWell(
        borderRadius: BorderRadius.circular(ZFRadius.full),
        hoverColor: danger ? ZFColors.error.withValues(alpha: 0.18) : p.overlay,
        onTap: onTap,
        child: SizedBox(
          width: 30,
          height: 26,
          child: Icon(icon, size: 16, color: p.textSecondary),
        ),
      ),
    );
  }
}
