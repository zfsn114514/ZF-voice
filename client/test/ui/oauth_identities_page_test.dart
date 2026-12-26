/// 第三方账号页：列出身份、分页与解绑确认。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/oauth_identities_page.dart';

import '../state/controller_test_support.dart';

Map<String, Object?> _identity(String provider, String subject) {
  return <String, Object?>{
    'provider': provider,
    'providerSubject': subject,
    'userId': '019a0000-0000-7000-8000-000000000001',
    'linkedAt': '2026-12-25T08:00:00.000000000Z',
  };
}

void main() {
  testWidgets('列出第三方身份、分页加载并解绑', (WidgetTester tester) async {
    final List<String> unlinked = <String>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/auth/oauth/identities' && request.method == 'GET') {
          final String? cursor = request.uri.queryParameters['cursor'];
          if (cursor == null) {
            return jsonResponse(
              pageBody(
                <Object?>[
                  _identity('google', 'google-subject-1'),
                  _identity('github', 'github-subject-2'),
                ],
                nextCursor: 'cursor-2',
                hasMore: true,
              ),
            );
          }
          return jsonResponse(
            pageBody(<Object?>[_identity('steam', '7656119')]),
          );
        }
        if (path.startsWith('/v1/auth/oauth/') && request.method == 'DELETE') {
          unlinked.add(path.split('/').last);
          return jsonResponse(null, statusCode: 204);
        }
        return errorResponse('not_found', 'unexpected $path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(home: OAuthIdentitiesPage(session: session)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Google'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);
    expect(find.text('Steam'), findsNothing);

    await tester.tap(find.byKey(const Key('identities-load-more')));
    await tester.pumpAndSettle();
    expect(find.text('Steam'), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const Key('identity-unlink-google')),
    );
    await tester.tap(find.byKey(const Key('identity-unlink-google')));
    await tester.pumpAndSettle();
    expect(find.textContaining('解绑后「Google」'), findsOneWidget);
    await tester.tap(find.byKey(const Key('identity-unlink-confirm')));
    await tester.pumpAndSettle();

    expect(unlinked, <String>['google']);
    expect(find.text('Google'), findsNothing);
    expect(find.text('已解绑「Google」'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);
  });

  testWidgets('关联第三方账号：回调后提交 linkToken 并刷新列表', (
    WidgetTester tester,
  ) async {
    bool linked = false;
    final List<ApiHttpRequest> linkRequests = <ApiHttpRequest>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/auth/oauth/identities' && request.method == 'GET') {
          return jsonResponse(
            pageBody(<Object?>[
              _identity('google', 'google-subject-1'),
              if (linked) _identity('github', 'github-subject-2'),
            ]),
          );
        }
        if (path == '/v1/auth/oauth/github/start') {
          return jsonResponse(loadExampleJson('oauthStart'));
        }
        if (path == '/v1/auth/oauth/github/callback') {
          final Map<String, Object?> callback =
              Map<String, Object?>.from(loadExampleJson('oauthCallback'));
          callback['requiresLinkConfirmation'] = true;
          callback['linkToken'] = 'link-token-0123456789abcdef';
          return jsonResponse(callback);
        }
        if (path == '/v1/auth/oauth/link') {
          linkRequests.add(request);
          linked = true;
          return jsonResponse(loadExampleJson('user'));
        }
        return errorResponse('not_found', 'unexpected $path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    tester.view.physicalSize = const Size(1000, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(home: OAuthIdentitiesPage(session: session)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('identities-link')));
    await tester.pumpAndSettle();
    expect(find.text('关联第三方账号'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('oauth-redirect')),
      'https://app.example/oauth/callback',
    );
    await tester.tap(find.byKey(const Key('oauth-start')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('oauth-authorization-url')), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('oauth-callback-url')),
      'https://app.example/oauth/callback?code=code-0123456789'
      '&state=abcdef0123456789abcdef0123456789',
    );
    await tester.ensureVisible(find.byKey(const Key('oauth-complete')));
    await tester.tap(find.byKey(const Key('oauth-complete')));
    await tester.pumpAndSettle();

    expect(linkRequests, hasLength(1));
    expect(decodeJsonBody(linkRequests.single)['linkToken'],
        'link-token-0123456789abcdef');
    expect(find.byKey(const Key('oauth-dialog')), findsNothing);
    expect(find.text('已关联第三方账号'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);
  });
}
