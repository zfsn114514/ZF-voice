/// 主题构建：深/浅 + 强调色（spec 2.6.1 / 任务 11）。
library;

import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

abstract final class ZFTheme {
  static ThemeData dark([ZFAccent accent = ZFAccent.blue]) =>
      _build(ZFPalette.dark, accent);

  static ThemeData light([ZFAccent accent = ZFAccent.blue]) =>
      _build(ZFPalette.light, accent);

  static ThemeData _build(ZFPalette palette, ZFAccent accent) {
    final ColorScheme scheme = ColorScheme(
      brightness: palette.brightness,
      primary: accent.color,
      onPrimary: Colors.white,
      secondary: accent.color.withValues(alpha: 0.75),
      onSecondary: Colors.white,
      surface: palette.card,
      onSurface: palette.textPrimary,
      error: ZFColors.error,
      onError: Colors.white,
      outline: palette.border,
    );

    final TextTheme textTheme = TextTheme(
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

    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: palette.background,
      cardColor: palette.card,
      dividerColor: palette.border,
      textTheme: textTheme,
      iconTheme: IconThemeData(color: palette.textSecondary, size: 20),
      splashFactory: InkSparkle.splashFactory,
      tooltipTheme: TooltipThemeData(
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
      extensions: <ThemeExtension<ZFPaletteExtension>>[
        ZFPaletteExtension(palette),
      ],
    );
  }
}

/// 让组件通过 `Theme.of(context).extension<ZFPaletteExtension>()` 取色板。
@immutable
class ZFPaletteExtension extends ThemeExtension<ZFPaletteExtension> {
  const ZFPaletteExtension(this.palette);

  final ZFPalette palette;

  @override
  ZFPaletteExtension copyWith({ZFPalette? palette}) =>
      ZFPaletteExtension(palette ?? this.palette);

  @override
  ZFPaletteExtension lerp(ThemeExtension<ZFPaletteExtension>? other, double t) =>
      this;

  static ZFPaletteExtension of(BuildContext context) =>
      Theme.of(context).extension<ZFPaletteExtension>() ??
      const ZFPaletteExtension(ZFPalette.dark);
}
