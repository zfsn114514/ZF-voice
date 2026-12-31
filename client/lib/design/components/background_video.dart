/// 本地视频背景播放器：循环、静音播放，暂停/恢复由外层状态机驱动。
///
/// 实现说明：用 `video_player` 统一 API，Windows 侧由 `video_player_win` 走系统
/// Media Foundation（不再捆绑 mpv/ANGLE，包体约省 36 MB），Android 侧由
/// `video_player_android` 承载。初始化失败时回退到 [fallback]（静态图/GIF），
/// 保证背景不会出现黑洞。
library;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

class BackgroundVideo extends StatefulWidget {
  const BackgroundVideo({
    super.key,
    required this.path,
    this.paused = false,
    this.fallback,
  });

  /// 本机视频文件绝对路径。
  final String path;

  /// 是否暂停播放（失焦 / 最小化时为 true，回前台恢复续播）。
  final bool paused;

  /// 视频不可用（解码失败/文件缺失）时显示的兜底图层。
  final Widget? fallback;

  @override
  State<BackgroundVideo> createState() => _BackgroundVideoState();
}

class _BackgroundVideoState extends State<BackgroundVideo> {
  VideoPlayerController? _controller;
  String? _opened;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open(widget.path, play: !widget.paused));
  }

  Future<void> _open(String path, {required bool play}) async {
    if (_opened == path && _controller != null) return;
    _opened = path;
    final VideoPlayerController? previous = _controller;
    _controller = null;
    _failed = false;
    if (previous != null) {
      await previous.dispose();
    }
    if (!File(path).existsSync()) {
      if (mounted) setState(() => _failed = true);
      return;
    }
    final VideoPlayerController controller =
        VideoPlayerController.file(File(path));
    try {
      await controller.setLooping(true);
      await controller.setVolume(0);
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() => _controller = controller);
      if (play) {
        await controller.play();
      }
    } catch (_) {
      await controller.dispose();
      if (mounted) setState(() => _failed = true);
    }
  }

  @override
  void didUpdateWidget(covariant BackgroundVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      unawaited(_open(widget.path, play: !widget.paused));
    } else if (widget.paused != oldWidget.paused) {
      final VideoPlayerController? controller = _controller;
      if (controller == null) return;
      unawaited(widget.paused ? controller.pause() : controller.play());
    }
  }

  @override
  void dispose() {
    unawaited(_controller?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final VideoPlayerController? controller = _controller;
    if (_failed) return widget.fallback ?? const SizedBox.shrink();
    if (controller == null || !controller.value.isInitialized) {
      return widget.fallback ?? const SizedBox.shrink();
    }
    final Size size = controller.value.size;
    if (size.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: SizedBox.expand(
        child: FittedBox(
          fit: BoxFit.cover,
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: VideoPlayer(controller),
          ),
        ),
      ),
    );
  }
}