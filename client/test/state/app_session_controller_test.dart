import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';

import 'controller_test_support.dart';

void main() {
  group('AppSessionController', () {
    test('登录成功后保存会话', () async {
      final AppSessionController controller = AppSessionController(
        client: buildTestClient(
          onSend: (ApiHttpRequest request) =>
              jsonResponse(loadExampleJson('auth')),
        ),
      );

      final bool ok = await controller.login(
        username: 'alice_01',
        password: 'correct-horse-battery',
      );

      expect(ok, isTrue);
      expect(controller.isAuthenticated, isTrue);
      expect(controller.session?.user.username, 'alice_01');
      expect(controller.error, isNull);
    });

    test('登录失败时保留错误码与请求 ID，且不建立会话', () async {
      const String requestId = '019a0000-0000-7000-8000-000000000001';
      final AppSessionController controller = AppSessionController(
        client: buildTestClient(
          onSend: (ApiHttpRequest request) => errorResponse(
            'unauthorized',
            '用户名或密码错误',
            statusCode: 401,
            requestId: requestId,
          ),
        ),
      );

      final bool ok = await controller.login(
        username: 'alice_01',
        password: 'wrong-password',
      );

      expect(ok, isFalse);
      expect(controller.isAuthenticated, isFalse);
      expect(controller.error?.code, ContractErrorCodes.unauthorized);
      expect(controller.errorText, contains('用户名或密码错误'));
      expect(controller.errorText, contains(requestId));
    });

    test('限流时展示 Retry-After 秒数', () async {
      final AppSessionController controller = AppSessionController(
        client: buildTestClient(
          onSend: (ApiHttpRequest request) => errorResponse(
            'rate_limited',
            'too many requests',
            statusCode: 429,
            headers: <String, String>{'retry-after': '30'},
          ),
        ),
      );

      final bool ok = await controller.login(
        username: 'alice_01',
        password: 'correct-horse-battery',
      );

      expect(ok, isFalse);
      expect(controller.error?.code, ContractErrorCodes.rateLimited);
      expect(controller.errorText, contains('请在 30 秒后重试'));
    });

    test('退出登录成功后清空本地会话', () async {
      final InMemorySessionStore store = InMemorySessionStore();
      await seedSession(store);
      final AppSessionController controller = AppSessionController(
        client: buildTestClient(
          onSend: (ApiHttpRequest request) => jsonResponse(null, statusCode: 204),
          sessionStore: store,
        ),
      );

      final bool ok = await controller.logout();

      expect(ok, isTrue);
      expect(controller.isAuthenticated, isFalse);
      expect(store.current, isNull);
    });

    test('退出时网络失败保留本地会话以便重试', () async {
      final InMemorySessionStore store = InMemorySessionStore();
      await seedSession(store);
      final AppSessionController controller = AppSessionController(
        client: buildTestClient(
          onSend: (ApiHttpRequest request) => errorResponse(
            'service_unavailable',
            'upstream unavailable',
            statusCode: 503,
          ),
          sessionStore: store,
        ),
      );

      final bool ok = await controller.logout();

      expect(ok, isFalse);
      expect(controller.isAuthenticated, isTrue);
    });

    test('reportUnauthorized 清空会话并通知监听者', () async {
      final InMemorySessionStore store = InMemorySessionStore();
      await seedSession(store);
      final AppSessionController controller = AppSessionController(
        client: buildTestClient(
          onSend: (ApiHttpRequest request) => jsonResponse(null, statusCode: 204),
          sessionStore: store,
        ),
      );
      int notifications = 0;
      controller.addListener(() => notifications += 1);

      controller.reportUnauthorized();
      await Future<void>.delayed(Duration.zero);

      expect(controller.isAuthenticated, isFalse);
      expect(store.current, isNull);
      expect(notifications, greaterThan(0));
    });
  });
}
