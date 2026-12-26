/// 根界面背景层：把用户选择的本地图片（含 GIF 动图）铺在页面内容之下。
///
/// 组件本身不读取设置，只接收已解析好的路径与效果参数，便于在测试里直接
/// 构造。图片不存在时不尝试解码，直接回落到底色，避免一张坏图让整个应用
/// 白屏或反复重试解码。
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 根据路径构造背景图片组件；默认用 `Image.file`，测试可注入替代实现。
typedef AppBackgroundImageBuilder = Widget Function(
  BuildContext context,
  String path,
  BoxFit fit,
  ImageErrorWidgetBuilder onError,
);

class AppBackground extends StatelessWidget {
  const AppBackground({
    super.key,
    required this.path,
    this.opacity = 1,
    this.blur = 0,
    this.imageBuilder,
    this.child,
  });

  /// 本机图片绝对路径；为空表示不显示背景。
  final String? path;
  final double opacity;

  /// 高斯模糊强度，0 表示不做模糊（也就不产生这项 GPU 开销）。
  final double blur;

  /// 测试注入的图片构造器；生产使用 `Image.file`。
  final AppBackgroundImageBuilder? imageBuilder;
  final Widget? child;

  static const Key imageKey = Key('app-background-image');
  static const Key fallbackKey = Key('app-background-fallback');

  @override
  Widget build(BuildContext context) {
    final Widget content = child ?? const SizedBox.expand();
    final String? target = path;
    if (target == null || target.trim().isEmpty) {
      return content;
    }
    final ColorScheme colors = Theme.of(context).colorScheme;
    Widget layer;
    if (!File(target).existsSync()) {
      layer = _fallback(colors);
    } else {
      final AppBackgroundImageBuilder build =
          imageBuilder ?? _defaultImageBuilder;
      layer = KeyedSubtree(
        key: imageKey,
        child: build(
          context,
          target,
          BoxFit.cover,
          (BuildContext context, Object error, StackTrace? stack) =>
              _fallback(colors),
        ),
      );
    }
    if (blur > 0) {
      layer = ImageFiltered(
        imageFilter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: layer,
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        // 背景层自身不参与命中测试，避免挡住页面手势。
        IgnorePointer(
          child: Opacity(
            opacity: opacity.clamp(0, 1).toDouble(),
            child: layer,
          ),
        ),
        if (child != null) child!,
      ],
    );
  }

  static Widget _defaultImageBuilder(
    BuildContext context,
    String path,
    BoxFit fit,
    ImageErrorWidgetBuilder onError,
  ) {
    return Image.file(
      File(path),
      fit: fit,
      width: double.infinity,
      height: double.infinity,
      gaplessPlayback: true,
      errorBuilder: onError,
    );
  }

  Widget _fallback(ColorScheme colors) {
    return ColoredBox(
      key: fallbackKey,
      color: colors.surface,
      child: const SizedBox.expand(),
    );
  }
}
