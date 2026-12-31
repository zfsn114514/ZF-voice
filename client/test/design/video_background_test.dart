import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/design/components/video_background.dart';

void main() {
  group('视频背景失焦暂停（任务 40 / AC-23）', () {
    test('后台/最小化暂停，回前台恢复', () {
      final VideoBackgroundController controller = VideoBackgroundController();
      expect(controller.paused, isFalse);

      controller.handleAppLifecycle(AppLifecycleState.inactive);
      expect(controller.paused, isTrue);
      controller.handleAppLifecycle(AppLifecycleState.paused);
      expect(controller.paused, isTrue);

      controller.handleAppLifecycle(AppLifecycleState.resumed);
      expect(controller.paused, isFalse);
    });

    test('disabled 时始终暂停', () {
      final VideoBackgroundController controller =
          VideoBackgroundController(enabled: false);
      expect(controller.paused, isTrue);
      controller.handleAppLifecycle(AppLifecycleState.resumed);
      expect(controller.paused, isTrue);
    });
  });
}
