/// OAuth 回调对话框：起始、回调交换与关联确认。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/url_opener.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/oauth_dialog.dart';

import '../state/controller_test_support.dart';

const String _redirect = 'https://app.example/oauth/callback';

Map<String, Object?> _callbackJson({
  required bool requiresLink,
  String? linkToken,
}) {
  final Map<String, Object?> json = Map<String, Object?>.from(
    loadExampleJson('oauthCallback'),
  );
  json['requiresLinkConfirmation'] = requiresLink;
  json['linkToken'] = linkToken;
  return json;
}

SendHandler _router({required bool requiresLink}) {
  return (ApiHttpRequest request) {
    final String path = request.uri.path;
    if (path == '/v1/auth/oauth/github/start') {
      return jsonResponse(loadExampleJson('oauthStart'));
    }
    if (path == '/v1/auth/oauth/github/callback') {
      return jsonResponse(
        _callbackJson(
          requiresLink: requiresLink,
          linkToken: requiresLink ? 'link-token-0123456789abcdef' : null,
        ),
      );
    }
    if (path == '/v1/auth/oauth/link') {
      return jsonResponse(loadExampleJson('user'));
    }
    return errorResponse('not_found', 'unexpected path $path', statusCode: 404);
  };
}

Future<AppSessionController> _pumpDialog(
  WidgetTester tester, {
  required bool requiresLink,
  UrlOpener? urlOpener,
}) async {
  final ControlPlaneClient client = buildTestClient(
    onSend: _router(requiresLink: requiresLink),
  );
  final AppSessionController session = AppSessionController(client: client);
  addTearDown(session.dispose);
  addTearDown(client.close);

  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => TextButton(
            key: const Key('open-oauth'),
            onPressed: () => OAuthDialog.show(
              context,
              client: client,
              session: session,
              urlOpener: urlOpener,
            ),
            child: const Text('OAuth'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const Key('open-oauth')));
  await tester.pumpAndSettle();
  return session;
}

Future<void> _startAndPasteCallback(WidgetTester tester) async {
  await tester.enterText(find.byKey(const Key('oauth-redirect')), _redirect);
  await tester.tap(find.byKey(const Key('oauth-start')));
  await tester.pumpAndSettle();
  expect(find.byKey(const Key('oauth-authorization-url')), findsOneWidget);

  await tester.enterText(
    find.byKey(const Key('oauth-callback-url')),
    '$_redirect?code=code-0123456789&state=abcdef0123456789abcdef0123456789',
  );
  await tester.ensureVisible(find.byKey(const Key('oauth-complete')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('oauth-complete')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('生成授权链接并粘贴回调 URL 完成登录', (WidgetTester tester) async {
    final AppSessionController session = await _pumpDialog(
      tester,
      requiresLink: false,
    );

    await _startAndPasteCallback(tester);

    expect(session.isAuthenticated, isTrue);
    expect(find.byKey(const Key('oauth-dialog')), findsNothing);
  });

  testWidgets('回调要求关联确认时提示先登录，不建立会话', (WidgetTester tester) async {
    final AppSessionController session = await _pumpDialog(
      tester,
      requiresLink: true,
    );

    await _startAndPasteCallback(tester);

    expect(find.byKey(const Key('oauth-error')), findsOneWidget);
    expect(session.isAuthenticated, isFalse);
    expect(find.byKey(const Key('oauth-dialog')), findsOneWidget);
  });

  testWidgets('非 https 回调地址不发起请求', (WidgetTester tester) async {
    await _pumpDialog(tester, requiresLink: false);

    await tester.enterText(
      find.byKey(const Key('oauth-redirect')),
      'http://insecure.example/callback',
    );
    await tester.tap(find.byKey(const Key('oauth-start')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('oauth-error')), findsOneWidget);
    expect(find.byKey(const Key('oauth-authorization-url')), findsNothing);
  });

  testWidgets('可在系统浏览器中打开授权链接', (WidgetTester tester) async {
    final List<String> opened = <String>[];
    final UrlOpener opener = UrlOpener(
      platformOverride: 'windows',
      starter: (String executable, List<String> arguments) async {
        opened.add(arguments.last);
        return true;
      },
    );
    await _pumpDialog(tester, requiresLink: false, urlOpener: opener);

    await tester.enterText(find.byKey(const Key('oauth-redirect')), _redirect);
    await tester.tap(find.byKey(const Key('oauth-start')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('oauth-open-browser')));
    await tester.pumpAndSettle();

    expect(opened, hasLength(1));
    expect(opened.single, startsWith('https://'));
    expect(find.text('已在系统浏览器打开授权页'), findsOneWidget);
  });
}
