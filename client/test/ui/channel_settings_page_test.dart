/// 频道设置页：PATCH 字段、密码清除、白名单增删与覆盖保存。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/channel_settings_page.dart';

import '../state/controller_test_support.dart';

const String kChannelId = '019a0000-0000-7000-8000-000000000004';
const String kUserOne = '019a0000-0000-7000-8000-000000000005';
const String kUserTwo = '019a0000-0000-7000-8000-000000000006';

Map<String, Object?> channelJson({
  String name = 'general',
  String visibility = 'private',
  bool passwordRequired = true,
  bool whitelistEnabled = true,
}) {
  return <String, Object?>{
    'channelId': kChannelId,
    'serverId': '019a0000-0000-7000-8000-000000000003',
    'name': name,
    'topic': 'Voice and chat',
    'visibility': visibility,
    'passwordRequired': passwordRequired,
    'whitelistEnabled': whitelistEnabled,
    'maxMembers': 50,
    'createdBy': '019a0000-0000-7000-8000-000000000001',
    'createdAt': '2026-12-25T08:00:00.000000000Z',
    'updatedAt': '2026-12-25T08:05:00.000000000Z',
  };
}

Channel channel({bool passwordRequired = true}) {
  return Channel.fromJson(channelJson(passwordRequired: passwordRequired));
}

Future<Channel?> pumpSettings(
  WidgetTester tester, {
  required AppSessionController session,
  required Channel value,
}) async {
  tester.view.physicalSize = const Size(1000, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  Channel? updated;
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => Center(
            child: FilledButton(
              key: const Key('open-channel-settings'),
              onPressed: () async {
                updated = await Navigator.of(context).push<Channel>(
                  MaterialPageRoute<Channel>(
                    builder: (_) => ChannelSettingsPage(
                      session: session,
                      channel: value,
                    ),
                  ),
                );
              },
              child: const Text('打开频道设置'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const Key('open-channel-settings')));
  await tester.pumpAndSettle();
  return updated;
}

void main() {
  testWidgets('保存基本设置并清除频道密码', (WidgetTester tester) async {
    Map<String, Object?>? patchBody;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/channels/$kChannelId/whitelist' &&
            request.method == 'GET') {
          return jsonResponse(<String, Object?>{
            'channelId': kChannelId,
            'userIds': <String>[kUserOne],
          });
        }
        if (request.uri.path == '/v1/channels/$kChannelId' &&
            request.method == 'PATCH') {
          patchBody = decodeJsonBody(request);
          return jsonResponse(
            channelJson(
              name: 'renamed',
              visibility: 'public',
              passwordRequired: false,
              whitelistEnabled: false,
            ),
          );
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    final Channel? result = await pumpSettings(
      tester,
      session: session,
      value: channel(),
    );
    expect(result, isNull);

    await tester.enterText(
      find.byKey(const Key('channel-settings-name')),
      'renamed',
    );
    await tester.tap(find.byKey(const Key('channel-settings-visibility')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('公开').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('channel-settings-clear-password')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('channel-settings-save')));
    await tester.pumpAndSettle();

    expect(patchBody, isNotNull);
    expect(patchBody!['name'], 'renamed');
    expect(patchBody!['visibility'], 'public');
    expect(patchBody!.containsKey('password'), isTrue);
    expect(patchBody!['password'], isNull);
  });

  testWidgets('白名单加载、添加、移除并覆盖保存', (WidgetTester tester) async {
    Map<String, Object?>? putBody;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/channels/$kChannelId/whitelist' &&
            request.method == 'GET') {
          return jsonResponse(<String, Object?>{
            'channelId': kChannelId,
            'userIds': <String>[kUserOne],
          });
        }
        if (request.uri.path == '/v1/channels/$kChannelId/whitelist' &&
            request.method == 'PUT') {
          putBody = decodeJsonBody(request);
          return jsonResponse(putBody!);
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpSettings(tester, session: session, value: channel());
    expect(find.text(kUserOne), findsOneWidget);

    await tester.tap(find.byKey(const Key('whitelist-remove-$kUserOne')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('whitelist-empty')), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('whitelist-input')),
      kUserTwo,
    );
    await tester.tap(find.byKey(const Key('whitelist-add-button')));
    await tester.pumpAndSettle();
    expect(find.text(kUserTwo), findsOneWidget);

    await tester.tap(find.byKey(const Key('whitelist-save')));
    await tester.pumpAndSettle();

    expect(putBody, isNotNull);
    expect(putBody!['channelId'], kChannelId);
    expect(putBody!['userIds'], <String>[kUserTwo]);
    expect(find.text('白名单已保存'), findsOneWidget);
  });

  testWidgets('无密码频道可新增频道密码', (WidgetTester tester) async {
    Map<String, Object?>? patchBody;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/channels/$kChannelId/whitelist' &&
            request.method == 'GET') {
          return jsonResponse(<String, Object?>{
            'channelId': kChannelId,
            'userIds': <String>[],
          });
        }
        if (request.uri.path == '/v1/channels/$kChannelId' &&
            request.method == 'PATCH') {
          patchBody = decodeJsonBody(request);
          return jsonResponse(channelJson(passwordRequired: true));
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpSettings(
      tester,
      session: session,
      value: channel(passwordRequired: false),
    );
    await tester.enterText(
      find.byKey(const Key('channel-settings-password')),
      'new-password-123',
    );
    await tester.tap(find.byKey(const Key('channel-settings-save')));
    await tester.pumpAndSettle();

    expect(patchBody, isNotNull);
    expect(patchBody!['password'], 'new-password-123');
  });

  testWidgets('非法白名单用户 ID 不提交', (WidgetTester tester) async {
    int puts = 0;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/channels/$kChannelId/whitelist' &&
            request.method == 'GET') {
          return jsonResponse(<String, Object?>{
            'channelId': kChannelId,
            'userIds': <String>[],
          });
        }
        if (request.method == 'PUT') {
          puts++;
          return jsonResponse(<String, Object?>{
            'channelId': kChannelId,
            'userIds': <String>[],
          });
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpSettings(tester, session: session, value: channel());
    await tester.enterText(
        find.byKey(const Key('whitelist-input')), 'not-a-uuid');
    await tester.tap(find.byKey(const Key('whitelist-add-button')));
    await tester.pumpAndSettle();

    expect(find.text('请输入合法的 UUIDv7 用户 ID'), findsOneWidget);
    expect(puts, 0);
  });
}
