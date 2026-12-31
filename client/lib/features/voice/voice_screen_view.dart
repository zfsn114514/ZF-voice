/// 屏幕共享画面：把网关透传的 SDK 视频轨道交给 LiveKit 渲染器。
///
/// 只有本文件直接依赖 `livekit_client` 的视频控件；控制器与其余界面
/// 仍通过不透明 `Object?` 引用轨道。
library;

import 'package:material_ui/material_ui.dart';
import 'package:livekit_client/livekit_client.dart'
    show VideoTrack, VideoTrackRenderer;

class VoiceScreenView extends StatelessWidget {
  const VoiceScreenView({super.key, required this.track});

  final Object? track;

  @override
  Widget build(BuildContext context) {
    final Object? value = track;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: value is VideoTrack
            ? VideoTrackRenderer(value)
            : ColoredBox(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Center(
                  child: Text(
                    '等待画面…',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ),
      ),
    );
  }
}
