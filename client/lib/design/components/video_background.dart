/// 视频/图片背景（spec FR-12 / AC-23）：失焦或最小化时暂停，回前台恢复。
///
/// 播放控制抽象为 [VideoBackgroundController]，便于单元测试验证暂停/恢复逻辑；
/// 具体原生播放器接入（Windows media_kit / Android video_player）在 M6 落地，
/// 当前图层先支持静态图/GIF。
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// 背景播放状态控制器：监听应用生命周期，前台恢复、后台暂停。
class VideoBackgroundController extends ChangeNotifier {
  VideoBackgroundController({this.enabled = true});

  bool enabled;
  bool _paused = false;

  /// 是否应暂停播放（失焦 / 最小化 / 无可用背景）。
  bool get paused => _paused || !enabled;

  /// 由外壳的 [WidgetsBindingObserver] 回调驱动。
  void handleAppLifecycle(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _paused = false;
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _paused = true;
        break;
    }
    notifyListeners();
  }

  /// 测试用：直接设置暂停态。
  void setPaused(bool value) {
    _paused = value;
    notifyListeners();
  }
}

class ZFVideoBackground extends StatelessWidget {
  const ZFVideoBackground({
    super.key,
    this.imagePath,
    this.opacity = AppearanceOpacity.defaultValue,
    this.blur = 0,
    this.maskOpacity = 0.55,
    this.videoChild,
  });

  /// 本地图片/GIF 路径；视频背景由 [videoChild] 提供。
  final String? imagePath;
  final double opacity;
  final double blur;
  final double maskOpacity;
  final Widget? videoChild;

  bool get _hasSource =>
      videoChild != null || (imagePath != null && imagePath!.isNotEmpty);

  @override
  Widget build(BuildContext context) {
    if (!_hasSource) return const SizedBox.shrink();
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        Opacity(
          opacity: opacity,
          child: blur > 0
              ? ImageFiltered(
                  imageFilter: _blurFilter(blur),
                  child: _source(),
                )
              : _source(),
        ),
        // 遮罩：保证前景文字对比度（无障碍 ≥ 4.5:1）。
        Container(color: Colors.black.withOpacity(maskOpacity)),
      ],
    );
  }

  Widget _source() {
    if (videoChild != null) return videoChild!;
    final File file = File(imagePath!);
    return Image.file(
      file,
      fit: BoxFit.cover,
      errorBuilder: (BuildContext ctx, Object err, StackTrace? st) =>
          const SizedBox.shrink(),
    );
  }

  static ui.ImageFilter _blurFilter(double radius) => ui.ImageFilter.blur(
        sigmaX: radius,
        sigmaY: radius,
      );
}

abstract final class AppearanceOpacity {
  static const double defaultValue = 0.35;
  static const double min = 0.05;
  static const double max = 1;
}
