/// 登录页：密码可见性切换与注册确认密码校验。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/auth_page.dart';

import '../state/controller_test_support.dart';

void main() {
  testWidgets('密码可切换可见性，注册时校验两次输入一致', (WidgetTester tester) async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) =>
          errorResponse('unexpected', '不应发起请求', statusCode: 500),
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(home: AuthPage(session: session)),
    );
    await tester.pumpAndSettle();

    TextField password =
        tester.widget<TextField>(find.byKey(const Key('auth-password')));
    expect(password.obscureText, isTrue);

    await tester.tap(find.byKey(const Key('auth-password-visibility')));
    await tester.pumpAndSettle();
    password = tester.widget<TextField>(find.byKey(const Key('auth-password')));
    expect(password.obscureText, isFalse);

    await tester.tap(find.byKey(const Key('auth-toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('auth-password-confirm')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('auth-username')), 'alice');
    await tester.enterText(
      find.byKey(const Key('auth-password')),
      'password-one',
    );
    await tester.enterText(
      find.byKey(const Key('auth-password-confirm')),
      'password-two',
    );
    await tester.tap(find.byKey(const Key('auth-submit')));
    await tester.pumpAndSettle();

    expect(find.text('两次输入的密码不一致'), findsOneWidget);
  });
}
