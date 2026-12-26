/// 服务器成员管理：列表、角色调整、禁言、封禁与踢出。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/server_members_page.dart';

import '../state/controller_test_support.dart';

const String kServerId = '019a0000-0000-7000-8000-000000000003';
const String kOwner = '019a0000-0000-7000-8000-000000000001';
const String kAdmin = '019a0000-0000-7000-8000-000000000002';
const String kMember = '019a0000-0000-7000-8000-000000000011';
const String kMuted = '019a0000-0000-7000-8000-000000000012';
const String kBanned = '019a0000-0000-7000-8000-000000000013';

Map<String, Object?> memberJson(
  String userId,
  String role,
  String nickname, {
  String? mutedUntil,
  String? bannedUntil,
}) {
  return <String, Object?>{
    'serverId': kServerId,
    'userId': userId,
    'role': role,
    'nickname': nickname,
    'joinedAt': '2026-12-25T08:00:00.000000000Z',
    'mutedUntil': mutedUntil,
    'bannedUntil': bannedUntil,
  };
}

List<Object?> members() => <Object?>[
      memberJson(kOwner, 'owner', 'Alice'),
      memberJson(kAdmin, 'admin', 'Bob'),
      memberJson(kMember, 'member', 'Carol'),
      memberJson(
        kMuted,
        'member',
        'Dave',
        mutedUntil: '2099-01-01T00:00:00.000000000Z',
      ),
      memberJson(
        kBanned,
        'member',
        'Eve',
        bannedUntil: '2099-01-01T00:00:00.000000000Z',
      ),
    ];

Map<String, Object?> moderationJson(String userId, String action) {
  return <String, Object?>{
    'recordId': '019a0000-0000-7000-8000-000000000020',
    'serverId': kServerId,
    'userId': userId,
    'action': action,
    'reason': null,
    'expiresAt': null,
    'createdBy': kOwner,
    'createdAt': '2026-12-26T04:00:00.000000000Z',
  };
}

Future<void> pumpMembers(
  WidgetTester tester, {
  required AppSessionController session,
}) async {
  tester.view.physicalSize = const Size(1000, 2200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: ServerMembersPage(
        session: session,
        serverId: kServerId,
        serverName: 'Alice Voice',
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('加载成员并区分角色与状态', (WidgetTester tester) async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/members') {
          return jsonResponse(pageBody(members()));
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpMembers(tester, session: session);

    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('Carol'), findsOneWidget);
    expect(find.text('已禁言'), findsOneWidget);
    expect(find.text('已封禁'), findsOneWidget);
    expect(find.byKey(const Key('member-menu-$kOwner')), findsNothing);
    expect(find.byKey(const Key('member-menu-$kAdmin')), findsOneWidget);
  });

  testWidgets('点击成员查看公开资料', (WidgetTester tester) async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/members') {
          return jsonResponse(pageBody(members()));
        }
        if (request.uri.path == '/v1/users/$kOwner/profile') {
          return jsonResponse(loadExampleJson('profile'));
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpMembers(tester, session: session);
    await tester.tap(find.text('Alice'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('member-profile-dialog')), findsOneWidget);
    expect(find.byKey(const Key('member-profile-name')), findsOneWidget);
    expect(find.text('Voice community owner'), findsOneWidget);

    await tester.tap(find.byKey(const Key('member-profile-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('member-profile-dialog')), findsNothing);
  });

  testWidgets('设为管理员提交 PATCH 并更新角色', (WidgetTester tester) async {
    Map<String, Object?>? patchBody;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/members') {
          return jsonResponse(pageBody(members()));
        }
        if (request.uri.path == '/v1/servers/$kServerId/members/$kMember' &&
            request.method == 'PATCH') {
          patchBody = decodeJsonBody(request);
          return jsonResponse(memberJson(kMember, 'admin', 'Carol'));
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpMembers(tester, session: session);
    await tester.tap(find.byKey(const Key('member-menu-$kMember')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('设为管理员'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('member-action-confirm')));
    await tester.pumpAndSettle();

    expect(patchBody, isNotNull);
    expect(patchBody!['role'], 'admin');
    expect(find.text('角色已更新'), findsOneWidget);
  });

  testWidgets('禁言 10 分钟与封禁提交对应的审核请求', (WidgetTester tester) async {
    final List<Map<String, Object?>> moderationBodies =
        <Map<String, Object?>>[];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/members') {
          return jsonResponse(pageBody(members()));
        }
        if (request.uri.path == '/v1/servers/$kServerId/mutes' &&
            request.method == 'POST') {
          final Map<String, Object?> body = decodeJsonBody(request);
          moderationBodies.add(body);
          return jsonResponse(
              moderationJson(body['userId']! as String, 'mute'));
        }
        if (request.uri.path == '/v1/servers/$kServerId/bans' &&
            request.method == 'POST') {
          final Map<String, Object?> body = decodeJsonBody(request);
          moderationBodies.add(body);
          return jsonResponse(moderationJson(body['userId']! as String, 'ban'));
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpMembers(tester, session: session);

    await tester.tap(find.byKey(const Key('member-menu-$kMember')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('禁言 10 分钟'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('member-menu-$kMember')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('封禁'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('member-action-confirm')));
    await tester.pumpAndSettle();

    expect(moderationBodies, hasLength(2));
    expect(moderationBodies.first['userId'], kMember);
    expect(moderationBodies.first['expiresAt'], isNotNull);
    expect(moderationBodies.last['userId'], kMember);
    expect(moderationBodies.last.containsKey('expiresAt'), isFalse);
  });

  testWidgets('解除禁言与解除封禁调用删除接口', (WidgetTester tester) async {
    bool unmuted = false;
    bool unbanned = false;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/members') {
          return jsonResponse(pageBody(members()));
        }
        if (request.uri.path == '/v1/servers/$kServerId/mutes/$kMuted' &&
            request.method == 'DELETE') {
          unmuted = true;
          return jsonResponse(<String, Object?>{});
        }
        if (request.uri.path == '/v1/servers/$kServerId/bans/$kBanned' &&
            request.method == 'DELETE') {
          unbanned = true;
          return jsonResponse(<String, Object?>{});
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpMembers(tester, session: session);

    await tester.tap(find.byKey(const Key('member-menu-$kMuted')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('解除禁言'));
    await tester.pumpAndSettle();
    expect(unmuted, isTrue);

    await tester.tap(find.byKey(const Key('member-menu-$kBanned')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('解除封禁'));
    await tester.pumpAndSettle();
    expect(unbanned, isTrue);
  });

  testWidgets('踢出成员需要确认并从列表移除', (WidgetTester tester) async {
    bool kicked = false;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/members') {
          return jsonResponse(pageBody(members()));
        }
        if (request.uri.path == '/v1/servers/$kServerId/members/$kMember' &&
            request.method == 'DELETE') {
          kicked = true;
          return jsonResponse(<String, Object?>{});
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpMembers(tester, session: session);
    await tester.tap(find.byKey(const Key('member-menu-$kMember')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('踢出成员'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('member-action-confirm')));
    await tester.pumpAndSettle();

    expect(kicked, isTrue);
    expect(find.text('Carol'), findsNothing);
    expect(find.text('已踢出成员'), findsOneWidget);
  });

  testWidgets('按昵称或用户 ID 搜索成员并提示空结果', (WidgetTester tester) async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/members') {
          return jsonResponse(pageBody(members()));
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpMembers(tester, session: session);
    expect(find.text('匹配 5 / 5'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('server-members-search')),
      'carol',
    );
    await tester.pumpAndSettle();

    expect(find.text('匹配 1 / 5'), findsOneWidget);
    expect(find.text('Carol'), findsOneWidget);
    expect(find.text('Alice'), findsNothing);

    await tester.enterText(
      find.byKey(const Key('server-members-search')),
      kMember.substring(kMember.length - 4),
    );
    await tester.pumpAndSettle();
    expect(find.text('Carol'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('server-members-search')),
      '不存在',
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('server-members-no-match')), findsOneWidget);
    expect(find.text('Carol'), findsNothing);
  });

  testWidgets('按角色与封禁状态筛选成员', (WidgetTester tester) async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers/$kServerId/members') {
          return jsonResponse(pageBody(members()));
        }
        return errorResponse('not_found', 'unexpected path', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpMembers(tester, session: session);
    expect(find.text('匹配 5 / 5'), findsOneWidget);

    await tester.tap(find.byKey(const Key('server-members-filter-admins')));
    await tester.pumpAndSettle();
    expect(find.text('匹配 2 / 5'), findsOneWidget);
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('Carol'), findsNothing);

    await tester.tap(find.byKey(const Key('server-members-filter-banned')));
    await tester.pumpAndSettle();
    expect(find.text('匹配 1 / 5'), findsOneWidget);
    expect(find.text('Eve'), findsOneWidget);
    expect(find.text('Alice'), findsNothing);

    await tester.tap(find.byKey(const Key('server-members-filter-members')));
    await tester.pumpAndSettle();
    expect(find.text('匹配 3 / 5'), findsOneWidget);
    expect(find.text('Carol'), findsOneWidget);
    expect(find.text('Dave'), findsOneWidget);

    await tester.tap(find.byKey(const Key('server-members-filter-all')));
    await tester.pumpAndSettle();
    expect(find.text('匹配 5 / 5'), findsOneWidget);
  });
}
