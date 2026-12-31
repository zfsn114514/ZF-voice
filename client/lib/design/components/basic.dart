/// 基础自绘组件（spec 2.6.2）：按钮、输入框、开关、徽章、骨架屏、空态、
/// 电平表、滑杆、提示条。禁止裸露 Material 默认控件样式。
library;

import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import '../tokens.dart';

/// 按钮语义。
enum ZFButtonVariant { primary, ghost, danger, subtle }

class ZFButton extends StatefulWidget {
  const ZFButton({
    super.key,
    required this.label,
    this.onPressed,
    this.variant = ZFButtonVariant.primary,
    this.icon,
    this.expand = false,
    this.enabled = true,
  });

  final String label;
  final VoidCallback? onPressed;
  final ZFButtonVariant variant;
  final IconData? icon;
  final bool expand;
  final bool enabled;

  @override
  State<ZFButton> createState() => _ZFButtonState();
}

class _ZFButtonState extends State<ZFButton> {
  bool _pressed = false;

  ({Color bg, Color fg, Border? border}) _style(ZFPalette p, Color accent) {
    switch (widget.variant) {
      case ZFButtonVariant.primary:
        return (bg: accent, fg: _onAccent(accent), border: null);
      case ZFButtonVariant.ghost:
        return (bg: Colors.transparent, fg: p.textPrimary, border: null);
      case ZFButtonVariant.danger:
        return (bg: ZFColors.error, fg: Colors.white, border: null);
      case ZFButtonVariant.subtle:
        return (
          bg: p.overlay,
          fg: p.textPrimary,
          border: Border.all(color: p.border),
        );
    }
  }

  /// 主色底上取深/浅反色文字（prism 的 onPrimary 语义）。
  Color _onAccent(Color accent) =>
      accent.computeLuminance() > 0.5 ? const Color(0xFF101216) : Colors.white;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final (:Color bg, :Color fg, :Border? border) = _style(p, accent);
    final bool disabled = !widget.enabled || widget.onPressed == null;
    final BorderRadius radius = BorderRadius.circular(ZFRadius.full);

    return AnimatedScale(
      scale: _pressed && !disabled ? ZFMotion.pressScale : 1,
      duration: ZFMotion.press,
      curve: ZFMotion.pressCurve,
      child: Opacity(
        opacity: disabled ? 0.45 : 1,
        child: Material(
          color: bg,
          borderRadius: radius,
          child: InkWell(
            borderRadius: radius,
            hoverColor: widget.variant == ZFButtonVariant.primary
                ? Colors.white.withValues(alpha: 0.12)
                : p.overlay,
            onTap: disabled ? null : widget.onPressed,
            onTapDown: (_) => setState(() => _pressed = true),
            onTapUp: (_) => setState(() => _pressed = false),
            onTapCancel: () => setState(() => _pressed = false),
            child: Container(
              constraints: const BoxConstraints(minHeight: 38),
              decoration: BoxDecoration(
                border: border,
                borderRadius: radius,
              ),
              padding: const EdgeInsets.symmetric(
                horizontal: ZFSpacing.lg,
                vertical: ZFSpacing.xs + 2,
              ),
              child: Row(
                mainAxisSize: widget.expand ? MainAxisSize.max : MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  if (widget.icon != null) ...[
                    Icon(widget.icon, size: 18, color: fg),
                    const SizedBox(width: ZFSpacing.sm),
                  ],
                  Text(
                    widget.label,
                    style: TextStyle(
                      color: fg,
                      fontSize: ZFText.bodySm,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 文本输入框（自绘外观，不使用默认 OutlineInputBorder）。
class ZFTextField extends StatefulWidget {
  const ZFTextField({
    super.key,
    this.controller,
    this.label,
    this.hint,
    this.obscure = false,
    this.maxLength,
    this.onSubmitted,
    this.textInputAction,
    this.autofocus = false,
    this.prefixIcon,
  });

  final TextEditingController? controller;
  final String? label;
  final String? hint;
  final bool obscure;
  final int? maxLength;
  final ValueChanged<String>? onSubmitted;
  final TextInputAction? textInputAction;
  final bool autofocus;
  final IconData? prefixIcon;

  @override
  State<ZFTextField> createState() => _ZFTextFieldState();
}

class _ZFTextFieldState extends State<ZFTextField> {
  late bool _obscured = widget.obscure;
  final FocusNode _focus = FocusNode();
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() => _focused = _focus.hasFocus));
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (widget.label != null) ...[
          Text(
            widget.label!,
            style: TextStyle(
              fontSize: ZFText.caption,
              color: p.textSecondary,
            ),
          ),
          const SizedBox(height: ZFSpacing.xs),
        ],
        Container(
          decoration: BoxDecoration(
            color: p.overlay,
            borderRadius: BorderRadius.circular(ZFRadius.full),
            border: Border.all(
              color: _focused ? Theme.of(context).colorScheme.primary : p.border,
              width: _focused ? 1.4 : 1,
            ),
          ),
          child: Row(
            children: <Widget>[
              if (widget.prefixIcon != null)
                Padding(
                  padding: const EdgeInsets.only(left: ZFSpacing.md),
                  child: Icon(widget.prefixIcon, size: 18, color: p.textSecondary),
                ),
              Expanded(
                child: TextField(
                  controller: widget.controller,
                  focusNode: _focus,
                  obscureText: _obscured,
                  maxLength: widget.maxLength,
                  autofocus: widget.autofocus,
                  textInputAction: widget.textInputAction,
                  onSubmitted: widget.onSubmitted,
                  style: TextStyle(fontSize: ZFText.body, color: p.textPrimary),
                  decoration: InputDecoration(
                    hintText: widget.hint,
                    hintStyle: TextStyle(color: p.textSecondary),
                    border: InputBorder.none,
                    counterText: '',
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: ZFSpacing.md,
                      vertical: ZFSpacing.md,
                    ),
                  ),
                ),
              ),
              if (widget.obscure)
                IconButton(
                  tooltip: _obscured ? '显示密码' : '隐藏密码',
                  onPressed: () => setState(() => _obscured = !_obscured),
                  icon: Icon(
                    _obscured ? Icons.visibility_off : Icons.visibility,
                    size: 18,
                    color: p.textSecondary,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 开关（自绘轨道 + 滑块）。
class ZFToggle extends StatelessWidget {
  const ZFToggle({
    super.key,
    required this.value,
    required this.onChanged,
    this.label,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (label != null) ...[
          Text(label!, style: TextStyle(fontSize: ZFText.bodySm, color: p.textPrimary)),
          const SizedBox(width: ZFSpacing.sm),
        ],
        GestureDetector(
          onTap: () => onChanged(!value),
          child: AnimatedContainer(
            duration: ZFMotion.standard,
            curve: ZFMotion.standardCurve,
            width: 44,
            height: 26,
            decoration: BoxDecoration(
              color: value ? accent : p.overlay,
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: p.border),
            ),
            child: AnimatedAlign(
              duration: ZFMotion.standard,
              curve: ZFMotion.standardCurve,
              alignment: value ? Alignment.centerRight : Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.all(3),
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 计数徽章；count <= 0 时不渲染。
class ZFBadge extends StatelessWidget {
  const ZFBadge({super.key, required this.count, this.color});

  final int count;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    return Container(
      constraints: const BoxConstraints(minWidth: 20, minHeight: 20),
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.xs),
      decoration: BoxDecoration(
        color: color ?? ZFColors.error,
        borderRadius: BorderRadius.circular(10),
      ),
      alignment: Alignment.center,
      child: Text(
        count > 99 ? '99+' : '$count',
        style: const TextStyle(
          color: Colors.white,
          fontSize: ZFText.caption,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// 骨架屏占位块。
class ZFSkeleton extends StatelessWidget {
  const ZFSkeleton({super.key, this.width, this.height, this.radius});

  final double? width;
  final double? height;
  final double? radius;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Container(
      width: width,
      height: height ?? ZFText.body,
      decoration: BoxDecoration(
        color: p.overlay,
        borderRadius: BorderRadius.circular(radius ?? ZFRadius.sm),
      ),
    );
  }
}

/// 空态占位：图标 + 标题 + 副文案 + 可选操作。
class ZFEmptyState extends StatelessWidget {
  const ZFEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.action,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 40, color: p.textSecondary),
          const SizedBox(height: ZFSpacing.md),
          Text(title, style: TextStyle(fontSize: ZFText.title, color: p.textPrimary)),
          if (subtitle != null) ...[
            const SizedBox(height: ZFSpacing.xs),
            Text(
              subtitle!,
              style: TextStyle(fontSize: ZFText.bodySm, color: p.textSecondary),
            ),
          ],
          if (action != null) ...[
            const SizedBox(height: ZFSpacing.lg),
            action!,
          ],
        ],
      ),
    );
  }
}

/// 电平表（0..1），用于 VAD/麦克风音量。
class ZFMeter extends StatelessWidget {
  const ZFMeter({super.key, required this.level, this.height = 6});

  final double level;
  final double height;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final double clamped = level.clamp(0, 1).toDouble();
    return ClipRRect(
      borderRadius: BorderRadius.circular(height / 2),
      child: Container(
        height: height,
        color: p.overlay,
        child: Align(
          alignment: Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: clamped,
            child: Container(
              color: clamped > 0.8
                  ? ZFColors.error
                  : Theme.of(context).colorScheme.primary,
            ),
          ),
        ),
      ),
    );
  }
}

/// 滑杆标签包装。
class ZFSlider extends StatelessWidget {
  const ZFSlider({
    super.key,
    required this.value,
    required this.onChanged,
    this.min = 0,
    this.max = 1,
    this.label,
  });

  final double value;
  final ValueChanged<double> onChanged;
  final double min;
  final double max;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (label != null)
          Text(label!, style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
        SliderTheme(
          data: SliderThemeData(
            activeTrackColor: Theme.of(context).colorScheme.primary,
            inactiveTrackColor: p.overlay,
            thumbColor: Colors.white,
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          ),
          child: Slider(
            value: value.clamp(min, max).toDouble(),
            min: min,
            max: max,
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }
}
