/// media_kit 本地视频背景播放器：循环、静音播放，暂停/恢复由外层状态机驱动。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

class BackgroundVideo extends StatefulWidget {
  const BackgroundVideo({super.key, required this.path, this.paused = false});

  /// 本机视频文件绝对路径。
  final String path;

  /// 是否暂停播放（失焦 / 最小化时为 true，回前台恢复续播）。
  final bool paused;

  @override
  State<BackgroundVideo> createState() => _BackgroundVideoState();
}

class _BackgroundVideoState extends State<BackgroundVideo> {
  late final Player _player = Player(
    configuration: const PlayerConfiguration(title: 'ZFVoice 背景', muted: true),
  );
  late final VideoController _controller = VideoController(_player);
  String? _opened;

  @override
  void initState() {
    super.initState();
    unawaited(_setup());
  }

  Future<void> _setup() async {
    await _player.setPlaylistMode(PlaylistMode.loop);
    await _player.setVolume(0);
    await _open(widget.path, play: !widget.paused);
  }

  Future<void> _open(String path, {required bool play}) async {
    if (_opened == path) return;
    _opened = path;
    final String uri = File(path).uri.toString();
    await _player.open(Media(uri), play: play);
  }

  @override
  void didUpdateWidget(covariant BackgroundVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      unawaited(_open(widget.path, play: !widget.paused));
    } else if (widget.paused != oldWidget.paused) {
      unawaited(widget.paused ? _player.pause() : _player.play());
    }
  }

  @override
  void dispose() {
    unawaited(_player.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Video(
      controller: _controller,
      fit: BoxFit.cover,
      controls: null,
      wakelock: false,
      pauseUponEnteringBackgroundMode: false,
      resumeUponEnteringForegroundMode: false,
    );
  }
}
