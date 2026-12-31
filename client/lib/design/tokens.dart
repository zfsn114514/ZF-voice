/// 设计令牌（spec 2.6.1）：颜色、间距、圆角、字号、动效。
///
/// 本文件为唯一视觉常量来源，禁止在业务代码里硬编码色值或魔法数字间距。
library;

import 'package:material_ui/material_ui.dart';
import 'package:prism_ui/prism_ui.dart' as p;

/// 强调色 / 种子色（spec 2.6.1 + 照搬 FlClash 的单种子色模型）：
/// 默认蓝，另提供青 / 紫 / 橙 / 绿四套可选；[monochrome] 为 ZFColorStyle.monochrome 专用。
enum ZFAccent {
  blue('默认蓝', Color(0xFF6E8BFF)),
  cyan('青', Color(0xFF35D0BA)),
  purple('紫', Color(0xFFA78BFA)),
  orange('橙', Color(0xFFFF9F45)),
  green('绿', Color(0xFF3DDC97)),
  monochrome('单色', Color(0xFF8A8F99));

  const ZFAccent(this.label, this.color);

  final String label;
  final Color color;

  /// 作为 prism_ui seededColorScheme 的种子色（单色模式用中性种子，实际由 ColorStyle 决定）。
  Color get seedColor => color;

  static ZFAccent fromStorage(Object? raw) {
    if (raw is! String) return ZFAccent.blue;
    for (final ZFAccent accent in values) {
      if (accent.name == raw) return accent;
    }
    return ZFAccent.blue;
  }
}

/// FlClash 的 4 档配色风格（照搬 prism_ui ColorStyle）。
enum ZFColorStyle {
  vivid('鲜艳', p.ColorStyle.vivid),
  tinted('着色', p.ColorStyle.tinted),
  soft('柔和', p.ColorStyle.soft),
  monochrome('单色', p.ColorStyle.monochrome);

  const ZFColorStyle(this.label, this.style);

  final String label;
  final p.ColorStyle style;

  static ZFColorStyle fromStorage(Object? raw) {
    if (raw is! String) return ZFColorStyle.soft;
    for (final ZFColorStyle s in values) {
      if (s.name == raw) return s;
    }
    return ZFColorStyle.soft;
  }
}

/// 照搬 FlClash 的 Liquid Glass 三档。
enum ZFGlass {
  off('关闭', null),
  standard('标准', p.LiquidGlassQuality.standard),
  ultra('极致', p.LiquidGlassQuality.ultra);

  const ZFGlass(this.label, this.quality);

  final String label;
  final p.LiquidGlassQuality? quality;

  static ZFGlass fromStorage(Object? raw) {
    if (raw is! String) return ZFGlass.standard;
    for (final ZFGlass g in values) {
      if (g.name == raw) return g;
    }
    return ZFGlass.standard;
  }
}

/// 语义与基础色板（深色为基准，浅色在 [ZFColorSchemePair] 内派生）。
abstract final class ZFColors {
  // ---- 深色 ----
  static const Color bgDark = Color(0xFF0B0C10);
  static const Color cardDark = Color(0xFF14161C);
  static const Color overlayDark = Color(0xFF1B1E26);
  static const Color borderDark = Color(0x14FFFFFF); // rgba(255,255,255,0.08)
  static const Color textPrimaryDark = Color(0xFFE8EAF0);
  static const Color textSecondaryDark = Color(0xFF9AA1AE);

  // ---- 浅色 ----
  static const Color bgLight = Color(0xFFF2F3F7);
  static const Color cardLight = Color(0xFFFFFFFF);
  static const Color overlayLight = Color(0xFFE9ECF3);
  static const Color borderLight = Color(0x140B0C10);
  static const Color textPrimaryLight = Color(0xFF14161C);
  static const Color textSecondaryLight = Color(0xFF5B6270);

  // ---- 语义色（深浅通用） ----
  static const Color online = Color(0xFF3DDC97);
  static const Color away = Color(0xFFFFB020);
  static const Color error = Color(0xFFFF5C5C);
  static const Color live = Color(0xFFFF3B5C);
  static const Color muted = Color(0xFF9AA1AE);
}

/// 一组深浅配对的颜色，供主题与组件查询。
@immutable
class ZFPalette {
  const ZFPalette({
    required this.background,
    required this.card,
    required this.overlay,
    required this.border,
    required this.textPrimary,
    required this.textSecondary,
    required this.brightness,
  });

  final Color background;
  final Color card;
  final Color overlay;
  final Color border;
  final Color textPrimary;
  final Color textSecondary;
  final Brightness brightness;

  static const ZFPalette dark = ZFPalette(
    background: ZFColors.bgDark,
    card: ZFColors.cardDark,
    overlay: ZFColors.overlayDark,
    border: ZFColors.borderDark,
    textPrimary: ZFColors.textPrimaryDark,
    textSecondary: ZFColors.textSecondaryDark,
    brightness: Brightness.dark,
  );

  static const ZFPalette light = ZFPalette(
    background: ZFColors.bgLight,
    card: ZFColors.cardLight,
    overlay: ZFColors.overlayLight,
    border: ZFColors.borderLight,
    textPrimary: ZFColors.textPrimaryLight,
    textSecondary: ZFColors.textSecondaryLight,
    brightness: Brightness.light,
  );
}

/// 间距阶梯（spec 2.6.1）。
abstract final class ZFSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
  static const double xxl = 32;
}

/// 圆角阶梯（照搬 prism_ui 的 AppCorner：xs 4 / sm 8 / md 16 / lg 20 / xl 24 / full 胶囊）。
abstract final class ZFRadius {
  /// 胶囊圆角（输入框、按钮、徽章、选中的列表行）。
  static const double full = 1000;
  static const double sm = 8;
  static const double md = 16;
  static const double lg = 20;
  static const double xl = 24;
}

/// 字号阶梯（spec 2.6.1），行高 1.45。
abstract final class ZFText {
  static const double caption = 11;
  static const double bodySm = 13;
  static const double body = 15;
  static const double title = 17;
  static const double headline = 22;
  static const double display = 28;

  static const double lineHeight = 1.45;

  static double heightFor(double fontSize) => fontSize * lineHeight;
}

/// 动效规范（spec 2.6.1）。
abstract final class ZFMotion {
  /// 标准 200 ms easeOutCubic。
  static const Duration standard = Duration(milliseconds: 200);

  /// 强调 240 ms Cubic(0.2, 0, 0, 1)。
  static const Duration emphasis = Duration(milliseconds: 240);

  /// 面板 260 ms。
  static const Duration panel = Duration(milliseconds: 260);

  /// 按压反馈 120 ms。
  static const Duration press = Duration(milliseconds: 120);

  /// 列表 stagger 间隔 40 ms。
  static const Duration stagger = Duration(milliseconds: 40);

  static const Curve standardCurve = Curves.easeOutCubic;
  static const Curve emphasisCurve = Cubic(0.2, 0, 0, 1);
  static const Curve pressCurve = Curves.easeInOut;

  /// 进入位移（fade + 8 px）。
  static const double enterOffset = 8;

  /// 按压缩放。
  static const double pressScale = 0.98;
}
