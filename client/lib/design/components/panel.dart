/// 面板、对话框与轻提示（spec 2.6.2 / 2.6.1 动效）。
library;

import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import '../tokens.dart';

/// 底部弹层：标题 + 内容，圆角顶部，260 ms 面板动效。
Future<T?> showZFSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  String? title,
}) {
  return showModalBottomSheet<T>(
    context: context,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black54,
    builder: (BuildContext sheetContext) => Container(
      margin: const EdgeInsets.all(ZFSpacing.md),
      padding: const EdgeInsets.all(ZFSpacing.lg),
      decoration: BoxDecoration(
        color: ZFPaletteExtension.of(context).palette.card,
        borderRadius: BorderRadius.circular(ZFRadius.lg),
        border: Border.all(color: ZFPaletteExtension.of(context).palette.border),
      ),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (title != null) ...[
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: ZFText.title,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: ZFSpacing.md),
              ],
              builder(sheetContext),
            ],
          ),
        ),
      ),
    ),
  );
}

/// 确认/提示对话框。
Future<bool?> showZFConfirm({
  required BuildContext context,
  required String title,
  String? message,
  String confirmLabel = '确定',
  String cancelLabel = '取消',
  bool danger = false,
}) {
  return showDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      backgroundColor: ZFPaletteExtension.of(context).palette.card,
      title: Text(title, style: const TextStyle(fontSize: ZFText.title)),
      content: message == null ? null : Text(message),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(cancelLabel, style: TextStyle(color: ZFPaletteExtension.of(context).palette.textSecondary)),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: danger ? ZFColors.error : Theme.of(context).colorScheme.primary,
          ),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
}

/// 轻提示：短暂浮于顶部，不阻塞操作。
abstract final class ZFToast {
  static OverlayEntry? _entry;

  static void show(BuildContext context, String message, {bool error = false}) {
    _entry?.remove();
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final OverlayEntry entry = OverlayEntry(
      builder: (BuildContext overlayContext) => Positioned(
        top: ZFSpacing.xl,
        left: ZFSpacing.xl,
        right: ZFSpacing.xl,
        child: Center(
          child: Material(
            color: p.overlay,
            borderRadius: BorderRadius.circular(ZFRadius.md),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: ZFSpacing.lg,
                vertical: ZFSpacing.md,
              ),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(ZFRadius.md),
                border: Border.all(color: error ? ZFColors.error : p.border),
              ),
              child: Text(
                message,
                style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm),
              ),
            ),
          ),
        ),
      ),
    );
    _entry = entry;
    Overlay.of(context).insert(entry);
    Future<void>.delayed(const Duration(seconds: 2)).then((_) {
      entry.remove();
      if (identical(_entry, entry)) _entry = null;
    });
  }
}
