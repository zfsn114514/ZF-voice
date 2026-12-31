/// 主题构建（照搬 FlClash）：单一种子色 + 4 档风格（ColorStyle）+ Liquid Glass。
///
/// 颜色全部由 prism_ui 的种子色算法（seededColorScheme / HCT）生成；
/// 旧的 ZFPalette / ZFPaletteExtension 保留（全仓库大量读取），改为从 prism 的
/// ColorScheme 派生。旧的 Material ThemeData 也继续提供（仍依赖 Material 组件的
/// 旧页面），同时新增 [prismTheme] 给 PrismApp 使用。
library;

import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' as m;
import 'package:prism_ui/prism_ui.dart' as p;

import 'tokens.dart';

abstract final class ZFTheme {
  /// prism_ui 色板：种子色 + 4 档风格 + 明/暗。
  static p.ColorScheme prismScheme(
    ZFAccent accent,
    Brightness brightness, [
    ZFColorStyle style = ZFColorStyle.soft,
  ]) {
    final ZFColorStyle effective =
        accent == ZFAccent.monochrome ? ZFColorStyle.monochrome : style;
    return p.seededColorScheme(
      seedColor: accent.seedColor,
      brightness: brightness,
      style: effective.style,
    );
  }

  /// 从 prism ColorScheme 派生旧 ZFPalette。
  static ZFPalette paletteOf(p.ColorScheme s) => ZFPalette(
        background: p.SurfaceLevel.page.colorOf(s),
        card: p.SurfaceLevel.card.colorOf(s),
        overlay: p.SurfaceLevel.block.colorOf(s),
        border: s.outlineVariant,
        textPrimary: s.onSurface,
        textSecondary: s.onSurfaceVariant,
        brightness: s.brightness,
      );

  /// PrismApp 的主题（FlClash 同款 ThemeData）。
  static p.ThemeData prismTheme({
    Brightness brightness = Brightness.dark,
    ZFAccent accent = ZFAccent.blue,
    ZFColorStyle style = ZFColorStyle.soft,
  }) =>
      p.ThemeData(colorScheme: prismScheme(accent, brightness, style));

  static m.ThemeData dark([
    ZFAccent accent = ZFAccent.blue,
    ZFColorStyle style = ZFColorStyle.soft,
  ]) =>
      _build(paletteOf(prismScheme(accent, Brightness.dark, style)), accent.color);

  static m.ThemeData light([
    ZFAccent accent = ZFAccent.blue,
    ZFColorStyle style = ZFColorStyle.soft,
  ]) =>
      _build(paletteOf(prismScheme(accent, Brightness.light, style)), accent.color);

  /// 把 prism 主题桥接成 Material ThemeData：旧页面照旧 `Theme.of(context)` /
  /// `ZFPaletteExtension.of(context)` 就能取到与 prism 一致的 FlClash 色板。
  static m.ThemeData materialFromPrism(BuildContext context) {
    final p.ColorScheme s = p.Theme.of(context).colorScheme;
    return _build(paletteOf(s), s.primary, onPrimary: s.onPrimary);
  }

  static m.ThemeData _build(ZFPalette palette, Color primary, {Color onPrimary = m.Colors.white}) {
    final m.ColorScheme scheme = m.ColorScheme(
      brightness: palette.brightness,
      primary: primary,
      onPrimary: onPrimary,
      secondary: primary.withValues(alpha: 0.75),
      onSecondary: onPrimary,
      surface: palette.card,
      onSurface: palette.textPrimary,
      error: ZFColors.error,
      onError: m.Colors.white,
      outline: palette.border,
    );

    final m.TextTheme textTheme = m.TextTheme(
      bodyLarge: TextStyle(
        fontSize: ZFText.body,
        height: ZFText.lineHeight,
        color: palette.textPrimary,
      ),
      bodyMedium: TextStyle(
        fontSize: ZFText.bodySm,
        height: ZFText.lineHeight,
        color: palette.textPrimary,
      ),
      bodySmall: TextStyle(
        fontSize: ZFText.caption,
        height: ZFText.lineHeight,
        color: palette.textSecondary,
      ),
      titleLarge: TextStyle(
        fontSize: ZFText.title,
        height: ZFText.lineHeight,
        fontWeight: FontWeight.w600,
        color: palette.textPrimary,
      ),
      headlineMedium: TextStyle(
        fontSize: ZFText.headline,
        height: ZFText.lineHeight,
        fontWeight: FontWeight.w600,
        color: palette.textPrimary,
      ),
    );

    return m.ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: palette.background,
      cardColor: palette.card,
      dividerColor: palette.border,
      textTheme: textTheme,
      iconTheme: m.IconThemeData(color: palette.textSecondary, size: 20),
      splashFactory: m.InkSparkle.splashFactory,
      tooltipTheme: m.TooltipThemeData(
        decoration: BoxDecoration(
          color: palette.overlay,
          borderRadius: BorderRadius.circular(ZFRadius.sm),
          border: Border.all(color: palette.border),
        ),
        textStyle: TextStyle(
          fontSize: ZFText.caption,
          color: palette.textPrimary,
        ),
      ),
      extensions: <m.ThemeExtension<ZFPaletteExtension>>[
        ZFPaletteExtension(palette),
      ],
    );
  }
}

/// 让组件通过 `Theme.of(context).extension<ZFPaletteExtension>()` 取色板。
@immutable
class ZFPaletteExtension extends m.ThemeExtension<ZFPaletteExtension> {
  const ZFPaletteExtension(this.palette);

  final ZFPalette palette;

  @override
  ZFPaletteExtension copyWith({ZFPalette? palette}) =>
      ZFPaletteExtension(palette ?? this.palette);

  @override
  ZFPaletteExtension lerp(m.ThemeExtension<ZFPaletteExtension>? other, double t) =>
      this;

  static ZFPaletteExtension of(BuildContext context) =>
      m.Theme.of(context).extension<ZFPaletteExtension>() ??
      const ZFPaletteExtension(ZFPalette.dark);
}
