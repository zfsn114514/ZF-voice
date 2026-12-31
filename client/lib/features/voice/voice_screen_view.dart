/// 屏幕共享画面：把网关透传的 SDK 视频轨道交给 LiveKit 渲染器。
///
/// 只有本文件直接依赖 `livekit_client` 的视频控件；控制器与其余界面
/// 仍通过不透明 `Object?` 引用轨道。
library;

import 'package:material_ui/material_ui.dart';
import 'package:livekit_client/livekit_client.dart'
    show VideoTrack, VideoTrackRenderer;

import '../../design/theme.dart';
import '../../design/tokens.dart';

class VoiceScreenView extends StatelessWidget {
  const VoiceScreenView({super.key, required this.track});

  final Object? track;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Object? value = track;
    final BorderRadius radius = BorderRadius.circular(ZFRadius.lg);
    return Container(
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: radius,
        border: Border.all(color: p.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: AspectRatio(
        aspectRatio: 16 / 9,
        child: value is VideoTrack
            ? VideoTrackRenderer(value)
            : ColoredBox(
                color: p.overlay,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.tv_off_outlined, size: 28, color: p.textSecondary),
                      const SizedBox(height: ZFSpacing.xs),
                      Text(
                        '等待画面…',
                        style: TextStyle(
                          fontSize: ZFText.bodySm,
                          color: p.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}
