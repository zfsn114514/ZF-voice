/// 直播小窗浮层：挂在应用根层 Stack 上，浮于所有路由内容之上。
///
/// 只在应用内盖住主界面（不做跨进程独立窗口）；可拖动、可还原、可关闭。
/// 会话与位置由 [LivePipController] 持有，路由切换不会销毁小窗。
library;

import 'package:material_ui/material_ui.dart';

import '../voice/voice_screen_view.dart';
import 'live_media_session.dart';
import 'live_pip_controller.dart';

class LivePipOverlay extends StatelessWidget {
  const LivePipOverlay({super.key, required this.controller, this.onRestore});

  final LivePipController controller;
  final VoidCallback? onRestore;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, _) {
        if (!controller.visible) return const SizedBox.shrink();
        final Size bounds = MediaQuery.sizeOf(context);
        final LiveWatchSession? session = controller.session;
        return Positioned(
          left: controller.position.dx,
          top: controller.position.dy,
          width: LivePipController.miniSize.width,
          height: LivePipController.miniSize.height,
          child: GestureDetector(
            onPanUpdate: (DragUpdateDetails details) => controller.move(
              controller.position + details.delta,
              bounds,
            ),
            child: Material(
              elevation: 10,
              borderRadius: BorderRadius.circular(12),
              clipBehavior: Clip.antiAlias,
              color: Colors.black,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Expanded(
                    child: session == null || !session.hasVideo
                        ? const Center(
                            child: Text('等待直播画面…',
                                style: TextStyle(color: Colors.white70, fontSize: 12)),
                          )
                        : VoiceScreenView(track: session.videoTrack),
                  ),
                  Container(
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    color: Colors.black54,
                    child: Row(
                      children: <Widget>[
                        const Icon(Icons.picture_in_picture_alt,
                            size: 14, color: Colors.white70),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            controller.title ?? '直播',
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 12),
                          ),
                        ),
                        IconButton(
                          // 浮层位于 Navigator 之上，没有 Overlay 祖先，不能用 Tooltip。
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(),
                          onPressed: onRestore,
                          icon: const Icon(Icons.open_in_full,
                              size: 16, color: Colors.white,
                              semanticLabel: '还原到观看页'),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(),
                          onPressed: controller.close,
                          icon: const Icon(Icons.close,
                              size: 16, color: Colors.white,
                              semanticLabel: '关闭小窗'),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
