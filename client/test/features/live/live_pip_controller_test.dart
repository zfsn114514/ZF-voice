import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/live/live_api.dart';
import 'package:zfvoice_client/features/live/live_media_session.dart';
import 'package:zfvoice_client/features/live/live_pip_controller.dart';
import 'package:zfvoice_client/features/live/live_pip_overlay.dart';

LiveStreamSummary _stream(String title) => LiveStreamSummary(
      id: 'live-1',
      title: title,
      ownerName: '主播',
    );

void main() {
  group('LivePipController 状态机', () {
    test('弹出：可见、持有会话与标题', () {
      final LivePipController controller = LivePipController();
      final LiveWatchSession session = LiveWatchSession();
      const LiveCredentials credentials = LiveCredentials(token: 't', room: 'r');

      controller.enter(session: session, stream: _stream('我的直播'), credentials: credentials);

      expect(controller.visible, isTrue);
      expect(controller.session, same(session));
      expect(controller.title, '我的直播');
      expect(controller.ownsSession, isTrue);
      controller.dispose();
    });

    test('拖动位置夹紧到边界内，不允许拖出屏幕', () {
      final LivePipController controller = LivePipController();
      controller.enter(session: LiveWatchSession(), stream: _stream('x'));

      const Size bounds = Size(1000, 700);
      final double maxX =
          (bounds.width - LivePipController.miniSize.width).clamp(0, bounds.width).toDouble();
      final double maxY =
          (bounds.height - LivePipController.miniSize.height).clamp(0, bounds.height).toDouble();

      controller.move(const Offset(-50, -30), bounds);
      expect(controller.position, Offset.zero);

      controller.move(Offset(maxX + 200, maxY + 200), bounds);
      expect(controller.position, Offset(maxX, maxY));

      controller.move(const Offset(120, 80), bounds);
      expect(controller.position, const Offset(120, 80));
      controller.dispose();
    });

    test('还原：取出快照并隐藏，控制器不再持有会话', () {
      final LivePipController controller = LivePipController();
      final LiveWatchSession session = LiveWatchSession();
      controller.enter(session: session, stream: _stream('还原测试'));

      final LivePipSnapshot? snapshot = controller.takeForRestore();

      expect(snapshot, isNotNull);
      expect(snapshot!.session, same(session));
      expect(controller.visible, isFalse);
      expect(controller.session, isNull);
      expect(controller.ownsSession, isFalse);
      controller.dispose();
    });

    test('关闭：断开会话并隐藏', () async {
      final LivePipController controller = LivePipController();
      final LiveWatchSession session = LiveWatchSession();
      controller.enter(session: session, stream: _stream('关闭测试'));

      await controller.close();

      expect(controller.visible, isFalse);
      expect(controller.session, isNull);
      expect(session.state, LiveMediaState.closed);
      controller.dispose();
    });

    test('无会话时还原返回 null', () {
      final LivePipController controller = LivePipController();
      expect(controller.takeForRestore(), isNull);
      controller.dispose();
    });
  });

  group('LivePipOverlay 路由存活', () {
    testWidgets('切换到其他路由后小窗仍在播放且可关闭', (WidgetTester tester) async {
      final LivePipController controller = LivePipController();
      controller.enter(session: LiveWatchSession(), stream: _stream('常驻小窗'));

      await tester.pumpWidget(MaterialApp(
        builder: (BuildContext context, Widget? child) => Stack(
          children: <Widget>[
            if (child != null) child,
            LivePipOverlay(controller: controller),
          ],
        ),
        home: Scaffold(
          body: Builder(
            builder: (BuildContext context) => ElevatedButton(
              onPressed: () => Navigator.of(context).pushNamed('/other'),
              child: const Text('去其他页'),
            ),
          ),
        ),
        routes: <String, WidgetBuilder>{
          '/other': (_) => const Scaffold(body: Text('其他页')),
        },
      ));

      // 初始：主页 + 小窗并存。
      expect(find.text('主页'), findsNothing);
      expect(find.text('常驻小窗'), findsOneWidget);

      // 导航到其他路由。
      await tester.tap(find.text('去其他页'));
      await tester.pumpAndSettle();

      expect(find.text('其他页'), findsOneWidget);
      expect(find.text('常驻小窗'), findsOneWidget);

      // 关闭小窗后浮层消失。
      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();
      expect(controller.visible, isFalse);
      expect(find.text('常驻小窗'), findsNothing);

      controller.dispose();
    });
  });
}
