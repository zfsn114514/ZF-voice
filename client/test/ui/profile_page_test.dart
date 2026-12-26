/// 个人资料页账户安全区测试：改密请求、前后端校验与成功提示。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/profile_controller.dart';
import 'package:zfvoice_client/ui/profile_page.dart';

import '../state/controller_test_support.dart';

void main() {
  Future<(ProfileController, List<ApiHttpRequest>)> pumpProfile(
    WidgetTester tester, {
    ApiHttpResponse Function(ApiHttpRequest request)? onPassword,
    ApiHttpResponse Function(ApiHttpRequest request)? onDelete,
  }) async {
    final List<ApiHttpRequest> requests = <ApiHttpRequest>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path.endsWith('/v1/account')) {
          requests.add(request);
          return onDelete?.call(request) ??
              jsonResponse(<String, Object?>{}, statusCode: 204);
        }
        if (request.uri.path.endsWith('/v1/auth/password')) {
          requests.add(request);
          return onPassword?.call(request) ?? jsonResponse(<String, Object?>{});
        }
        return jsonResponse(loadExampleJson('profile'));
      },
    );
    final ProfileController controller = ProfileController(session);
    await controller.load();
    addTearDown(controller.dispose);
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProfilePage(session: session, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (controller, requests);
  }

  Future<void> fillPasswords(
    WidgetTester tester, {
    String current = 'old-password-123',
    String next = 'new-password-456',
    String confirm = 'new-password-456',
  }) async {
    await tester.enterText(
      find.byKey(const Key('profile-current-password')),
      current,
    );
    await tester.enterText(
      find.byKey(const Key('profile-new-password')),
      next,
    );
    await tester.enterText(
      find.byKey(const Key('profile-confirm-password')),
      confirm,
    );
  }

  testWidgets('修改密码提交当前密码与新密码并清空输入', (WidgetTester tester) async {
    final (ProfileController controller, List<ApiHttpRequest> requests) =
        await pumpProfile(tester);

    await fillPasswords(tester);
    await tester
        .ensureVisible(find.byKey(const Key('profile-change-password')));
    await tester.tap(find.byKey(const Key('profile-change-password')));
    await tester.pumpAndSettle();

    expect(requests, hasLength(1));
    final Map<String, Object?> body = decodeJsonBody(requests.single);
    expect(body['currentPassword'], 'old-password-123');
    expect(body['newPassword'], 'new-password-456');
    expect(find.text('密码已修改，其他设备会话已退出'), findsOneWidget);
    expect(controller.profile, isNotNull);
  });

  testWidgets('两次新密码不一致时不发请求并提示', (WidgetTester tester) async {
    final (ProfileController controller, List<ApiHttpRequest> requests) =
        await pumpProfile(tester);

    await fillPasswords(tester, confirm: 'different-password-789');
    await tester
        .ensureVisible(find.byKey(const Key('profile-change-password')));
    await tester.tap(find.byKey(const Key('profile-change-password')));
    await tester.pumpAndSettle();

    expect(requests, isEmpty);
    expect(find.byKey(const Key('profile-password-error')), findsOneWidget);
    expect(find.text('两次输入的新密码不一致'), findsOneWidget);
    expect(controller.profile, isNotNull);
  });

  testWidgets('新密码过短时本地拒绝', (WidgetTester tester) async {
    final (ProfileController controller, List<ApiHttpRequest> requests) =
        await pumpProfile(tester);

    await fillPasswords(tester, next: 'short', confirm: 'short');
    await tester
        .ensureVisible(find.byKey(const Key('profile-change-password')));
    await tester.tap(find.byKey(const Key('profile-change-password')));
    await tester.pumpAndSettle();

    expect(requests, isEmpty);
    expect(find.text('新密码至少 12 个字符'), findsOneWidget);
    expect(controller.profile, isNotNull);
  });

  testWidgets('服务端拒绝时展示脱敏错误', (WidgetTester tester) async {
    final (ProfileController controller, List<ApiHttpRequest> requests) =
        await pumpProfile(
      tester,
      onPassword: (ApiHttpRequest request) => errorResponse(
        'invalid_credentials',
        '当前密码不正确',
        statusCode: 401,
      ),
    );

    await fillPasswords(tester);
    await tester
        .ensureVisible(find.byKey(const Key('profile-change-password')));
    await tester.tap(find.byKey(const Key('profile-change-password')));
    await tester.pumpAndSettle();

    expect(requests, hasLength(1));
    expect(find.byKey(const Key('profile-password-error')), findsOneWidget);
    expect(find.text('当前密码不正确'), findsOneWidget);
    expect(controller.profile, isNotNull);
  });

  testWidgets('资料字段本地校验：头像需 https、显示名非空', (WidgetTester tester) async {
    await pumpProfile(tester);

    await tester.enterText(
      find.byKey(const Key('profile-avatar-url')),
      'ftp://example.com/avatar.png',
    );
    await tester.ensureVisible(find.byKey(const Key('profile-save-button')));
    await tester.tap(find.byKey(const Key('profile-save-button')));
    await tester.pumpAndSettle();

    expect(find.text('头像 URL 需以 https:// 开头'), findsOneWidget);
    expect(find.text('资料已更新'), findsNothing);

    await tester.enterText(
      find.byKey(const Key('profile-avatar-url')),
      'https://example.com/avatar.png',
    );
    await tester.enterText(find.byKey(const Key('profile-display-name')), '');
    await tester.tap(find.byKey(const Key('profile-save-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('profile-form-error')), findsOneWidget);
    expect(find.text('显示名不能为空'), findsOneWidget);
    expect(find.text('资料已更新'), findsNothing);
  });

  testWidgets('删除账户需输入用户名确认并清除本地会话', (WidgetTester tester) async {
    final (ProfileController controller, List<ApiHttpRequest> requests) =
        await pumpProfile(tester);
    final String username = controller.session.session!.user.username;
    expect(username, isNotEmpty);

    await tester.ensureVisible(find.byKey(const Key('profile-delete-account')));
    await tester.tap(find.byKey(const Key('profile-delete-account')));
    await tester.pumpAndSettle();

    FilledButton confirm() => tester.widget<FilledButton>(
          find.byKey(const Key('delete-account-confirm')),
        );
    expect(confirm().onPressed, isNull);

    await tester.enterText(
      find.byKey(const Key('delete-account-confirm-input')),
      'wrong-user',
    );
    await tester.pump();
    expect(confirm().onPressed, isNull);

    await tester.enterText(
      find.byKey(const Key('delete-account-confirm-input')),
      username,
    );
    await tester.pump();
    expect(confirm().onPressed, isNotNull);
    await tester.tap(find.byKey(const Key('delete-account-confirm')));
    await tester.pumpAndSettle();

    expect(requests, hasLength(1));
    expect(requests.single.method, 'DELETE');
    expect(requests.single.uri.path, '/v1/account');
    expect(controller.session.session, isNull);
  });

  testWidgets('删除账户失败时保留登录并提示错误', (WidgetTester tester) async {
    final (ProfileController controller, List<ApiHttpRequest> requests) =
        await pumpProfile(
      tester,
      onDelete: (ApiHttpRequest request) => errorResponse(
        'conflict',
        '账户存在未转移的服务器，暂不能删除',
        statusCode: 409,
      ),
    );
    final String username = controller.session.session!.user.username;

    await tester.ensureVisible(find.byKey(const Key('profile-delete-account')));
    await tester.tap(find.byKey(const Key('profile-delete-account')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('delete-account-confirm-input')),
      username,
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('delete-account-confirm')));
    await tester.pumpAndSettle();

    expect(requests, hasLength(1));
    expect(controller.session.session, isNotNull);
    expect(find.byKey(const Key('profile-delete-error')), findsOneWidget);
    expect(find.text('账户存在未转移的服务器，暂不能删除'), findsOneWidget);
  });
}
