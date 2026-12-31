/// 应用外观设置：主题模式、强调色与自定义背景。
///
/// 与语音设置一样只保存在本机，不进入控制平面契约。读取失败时回落到深色
/// 主题，避免设置文件损坏导致应用无法启动。背景只记录本机绝对路径，图片
/// 复制走文件系统，设置文件本身不存图片数据。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';

import '../design/tokens.dart';

enum AppAppearanceMode {
  system('跟随系统'),
  light('浅色'),
  dark('深色');

  const AppAppearanceMode(this.label);

  final String label;

  ThemeMode get themeMode {
    switch (this) {
      case AppAppearanceMode.system:
        return ThemeMode.system;
      case AppAppearanceMode.light:
        return ThemeMode.light;
      case AppAppearanceMode.dark:
        return ThemeMode.dark;
    }
  }

  static AppAppearanceMode fromStorage(Object? raw) {
    if (raw is! String) {
      return AppAppearanceMode.dark;
    }
    for (final AppAppearanceMode mode in values) {
      if (mode.name == raw) {
        return mode;
      }
    }
    return AppAppearanceMode.dark;
  }
}

enum AppAppearanceAccent {
  violet('紫罗兰', Color(0xFF8B78FF)),
  cyan('青蓝', Color(0xFF35C8E8)),
  emerald('翡翠', Color(0xFF35C98A)),
  amber('琥珀', Color(0xFFE5A33C)),
  rose('玫瑰', Color(0xFFE56A93));

  const AppAppearanceAccent(this.label, this.color);

  final String label;
  final Color color;

  static AppAppearanceAccent fromStorage(Object? raw) {
    if (raw is! String) {
      return AppAppearanceAccent.violet;
    }
    for (final AppAppearanceAccent accent in values) {
      if (accent.name == raw) {
        return accent;
      }
    }
    return AppAppearanceAccent.violet;
  }
}

class AppearanceSettings {
  const AppearanceSettings({
    this.mode = AppAppearanceMode.dark,
    this.accent = AppAppearanceAccent.violet,
    this.seed = ZFAccent.blue,
    this.colorStyle = ZFColorStyle.soft,
    this.glass = ZFGlass.standard,
    this.reduceMotion = false,
    this.backgroundPath,
    this.backgroundOpacity = defaultBackgroundOpacity,
    this.backgroundBlur = 0,
    this.backgroundMask = defaultBackgroundMask,
    this.backgroundVideoPath,
  });

  /// 背景不透明度默认值：足以看见画面，又不至于压过前景文字。
  static const double defaultBackgroundOpacity = 0.35;

  /// 遮罩强度默认值（0~1）：保证前景文字对比度。
  static const double defaultBackgroundMask = 0.55;

  /// 允许的透明度下限，低于该值背景几乎不可见，容易让用户误以为未生效。
  static const double minBackgroundOpacity = 0.05;

  /// 模糊上限；0 表示不做模糊处理，也就是关闭这项 GPU 开销。
  static const double maxBackgroundBlur = 24;

  final AppAppearanceMode mode;
  final AppAppearanceAccent accent;

  /// FlClash 模型：单一种子色 + 4 档配色风格 + Liquid Glass 质量。
  final ZFAccent seed;
  final ZFColorStyle colorStyle;
  final ZFGlass glass;
  final bool reduceMotion;

  /// 本机背景图片/GIF 绝对路径；为空表示使用纯色主题背景。
  final String? backgroundPath;

  /// 本机视频背景绝对路径；优先于图片/GIF 背景。
  final String? backgroundVideoPath;
  final double backgroundOpacity;
  final double backgroundBlur;
  final double backgroundMask;

  bool get hasBackground =>
      (backgroundPath != null && backgroundPath!.trim().isNotEmpty) ||
      (backgroundVideoPath != null && backgroundVideoPath!.trim().isNotEmpty);

  AppearanceSettings copyWith({
    AppAppearanceMode? mode,
    AppAppearanceAccent? accent,
    ZFAccent? seed,
    ZFColorStyle? colorStyle,
    ZFGlass? glass,
    bool? reduceMotion,
    String? backgroundPath,
    bool clearBackground = false,
    double? backgroundOpacity,
    double? backgroundBlur,
    double? backgroundMask,
    String? backgroundVideoPath,
    bool clearVideoBackground = false,
  }) {
    return AppearanceSettings(
      mode: mode ?? this.mode,
      accent: accent ?? this.accent,
      seed: seed ?? this.seed,
      colorStyle: colorStyle ?? this.colorStyle,
      glass: glass ?? this.glass,
      reduceMotion: reduceMotion ?? this.reduceMotion,
      backgroundPath:
          clearBackground ? null : (backgroundPath ?? this.backgroundPath),
      backgroundVideoPath: clearVideoBackground
          ? null
          : (backgroundVideoPath ?? this.backgroundVideoPath),
      backgroundOpacity: backgroundOpacity ?? this.backgroundOpacity,
      backgroundBlur: backgroundBlur ?? this.backgroundBlur,
      backgroundMask: backgroundMask ?? this.backgroundMask,
    );
  }

  Map<String, Object?> toJson() {
    return <String, Object?>{
      'version': 4,
      'mode': mode.name,
      'accent': accent.name,
      'seed': seed.name,
      'colorStyle': colorStyle.name,
      'glass': glass.name,
      'reduceMotion': reduceMotion,
      'backgroundPath': backgroundPath,
      'backgroundVideoPath': backgroundVideoPath,
      'backgroundOpacity': backgroundOpacity,
      'backgroundBlur': backgroundBlur,
      'backgroundMask': backgroundMask,
    };
  }

  static AppearanceSettings fromJson(Map<String, Object?> json) {
    final Object? rawPath = json['backgroundPath'];
    final String? path =
        rawPath is String && rawPath.trim().isNotEmpty ? rawPath.trim() : null;
    final Object? rawVideo = json['backgroundVideoPath'];
    final String? videoPath =
        rawVideo is String && rawVideo.trim().isNotEmpty ? rawVideo.trim() : null;
    return AppearanceSettings(
      mode: AppAppearanceMode.fromStorage(json['mode']),
      accent: AppAppearanceAccent.fromStorage(json['accent']),
      seed: ZFAccent.fromStorage(json['seed']),
      colorStyle: ZFColorStyle.fromStorage(json['colorStyle']),
      glass: ZFGlass.fromStorage(json['glass']),
      reduceMotion: json['reduceMotion'] == true,
      backgroundPath: path,
      backgroundVideoPath: videoPath,
      backgroundOpacity: _clampDouble(
        json['backgroundOpacity'],
        defaultBackgroundOpacity,
        minBackgroundOpacity,
        1,
      ),
      backgroundBlur: _clampDouble(
        json['backgroundBlur'],
        0,
        0,
        maxBackgroundBlur,
      ),
      backgroundMask: _clampDouble(
        json['backgroundMask'],
        defaultBackgroundMask,
        0,
        1,
      ),
    );
  }

  static double _clampDouble(
    Object? raw,
    double fallback,
    double min,
    double max,
  ) {
    if (raw is! num || raw.isNaN) {
      return fallback;
    }
    return raw.toDouble().clamp(min, max);
  }
}

/// 外观设置存储抽象；测试注入内存实现，生产写入应用支持目录。
abstract class AppearanceSettingsStore {
  Future<AppearanceSettings?> load();

  Future<void> save(AppearanceSettings settings);
}

class FileAppearanceSettingsStore implements AppearanceSettingsStore {
  FileAppearanceSettingsStore({
    Future<Directory> Function()? directoryProvider,
  }) : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  static const String fileName = 'appearance_settings.json';

  Future<File> _file() async {
    final Directory directory = await _directoryProvider();
    return File('${directory.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<AppearanceSettings?> load() async {
    try {
      final File file = await _file();
      if (!await file.exists()) {
        return null;
      }
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) {
        return null;
      }
      return AppearanceSettings.fromJson(decoded.cast<String, Object?>());
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> save(AppearanceSettings settings) async {
    try {
      final File file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(settings.toJson()), flush: true);
    } catch (_) {
      // 外观设置持久化是尽力而为，失败不改变当前会话。
    }
  }
}

class AppearanceController extends ChangeNotifier {
  AppearanceController({AppearanceSettingsStore? store})
      : _store = store ?? FileAppearanceSettingsStore();

  final AppearanceSettingsStore _store;
  AppearanceSettings _settings = const AppearanceSettings();
  Future<void> _saveQueue = Future<void>.value();
  int _revision = 0;

  AppAppearanceMode get mode => _settings.mode;
  AppAppearanceAccent get accent => _settings.accent;
  ZFAccent get seed => _settings.seed;
  ZFColorStyle get colorStyle => _settings.colorStyle;
  ZFGlass get glass => _settings.glass;
  bool get reduceMotion => _settings.reduceMotion;
  String? get backgroundPath => _settings.backgroundPath;
  String? get backgroundVideoPath => _settings.backgroundVideoPath;
  bool get hasBackground => _settings.hasBackground;
  double get backgroundOpacity => _settings.backgroundOpacity;
  double get backgroundBlur => _settings.backgroundBlur;
  double get backgroundMask => _settings.backgroundMask;
  AppearanceSettings get settings => _settings;

  Future<void> load() async {
    final int revision = _revision;
    final AppearanceSettings? loaded = await _store.load();
    if (loaded == null || revision != _revision) {
      return;
    }
    _settings = loaded;
    notifyListeners();
  }

  Future<void> setMode(AppAppearanceMode mode) async {
    if (mode == _settings.mode) {
      return;
    }
    _settings = _settings.copyWith(mode: mode);
    _revision++;
    notifyListeners();
    await _persist();
  }

  Future<void> setAccent(AppAppearanceAccent accent) async {
    if (accent == _settings.accent) {
      return;
    }
    _settings = _settings.copyWith(accent: accent);
    _revision++;
    notifyListeners();
    await _persist();
  }

  /// 种子色（FlClash 的单种子色模型）。
  Future<void> setSeed(ZFAccent seed) async {
    if (seed == _settings.seed) {
      return;
    }
    _settings = _settings.copyWith(seed: seed);
    _revision++;
    notifyListeners();
    await _persist();
  }

  /// 配色风格：vivid / tinted / soft / monochrome。
  Future<void> setColorStyle(ZFColorStyle style) async {
    if (style == _settings.colorStyle) {
      return;
    }
    _settings = _settings.copyWith(colorStyle: style);
    _revision++;
    notifyListeners();
    await _persist();
  }

  /// Liquid Glass 质量：off / standard / ultra。
  Future<void> setGlass(ZFGlass glass) async {
    if (glass == _settings.glass) {
      return;
    }
    _settings = _settings.copyWith(glass: glass);
    _revision++;
    notifyListeners();
    await _persist();
  }

  Future<void> setReduceMotion(bool reduceMotion) async {
    if (reduceMotion == _settings.reduceMotion) {
      return;
    }
    _settings = _settings.copyWith(reduceMotion: reduceMotion);
    _revision++;
    notifyListeners();
    await _persist();
  }

  /// 设置背景图片（支持 PNG/JPEG/WebP 与 GIF 动图）；传 null 等于清除。
  Future<void> setBackgroundPath(String? path) async {
    final String? normalized =
        path == null || path.trim().isEmpty ? null : path.trim();
    if (normalized == _settings.backgroundPath) {
      return;
    }
    _settings = _settings.copyWith(
      backgroundPath: normalized,
      clearBackground: normalized == null,
    );
    _revision++;
    notifyListeners();
    await _persist();
  }

  Future<void> setBackgroundOpacity(double opacity) async {
    final double next =
        opacity.clamp(AppearanceSettings.minBackgroundOpacity, 1).toDouble();
    if (next == _settings.backgroundOpacity) {
      return;
    }
    _settings = _settings.copyWith(backgroundOpacity: next);
    _revision++;
    notifyListeners();
    await _persist();
  }

  Future<void> setBackgroundBlur(double blur) async {
    final double next =
        blur.clamp(0, AppearanceSettings.maxBackgroundBlur).toDouble();
    if (next == _settings.backgroundBlur) {
      return;
    }
    _settings = _settings.copyWith(backgroundBlur: next);
    _revision++;
    notifyListeners();
    await _persist();
  }

  /// 设置视频背景；传 null 等于清除。
  Future<void> setBackgroundVideoPath(String? path) async {    final String? normalized =
        path == null || path.trim().isEmpty ? null : path.trim();
    if (normalized == _settings.backgroundVideoPath) {
      return;
    }
    _settings = _settings.copyWith(
      backgroundVideoPath: normalized,
      clearVideoBackground: normalized == null,
    );
    _revision++;
    notifyListeners();
    await _persist();
  }

  Future<void> setBackgroundMask(double mask) async {
    final double next = mask.clamp(0, 1).toDouble();
    if (next == _settings.backgroundMask) {
      return;
    }
    _settings = _settings.copyWith(backgroundMask: next);
    _revision++;
    notifyListeners();
    await _persist();
  }

  /// 同时清除图片 / GIF 与视频背景。
  Future<void> clearBackground() async {
    if (!_settings.hasBackground) return;
    _settings = _settings.copyWith(
      clearBackground: true,
      clearVideoBackground: true,
    );
    _revision++;
    notifyListeners();
    await _persist();
  }

  Future<void> _persist() {
    final AppearanceSettings snapshot = _settings;
    _saveQueue = _saveQueue.then((_) => _store.save(snapshot));
    return _saveQueue;
  }
}
