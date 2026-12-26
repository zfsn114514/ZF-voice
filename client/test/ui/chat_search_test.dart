/// 频道内消息搜索：按内容/发送者过滤、计数与空结果提示。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/voice_sound_player.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/channel_page.dart';

import '../features/voice/voice_test_support.dart';
import '../state/controller_test_support.dart';

const String kChannelId = '019a0000-0000-7000-8000-000000000004';
const String kServerId = '019a0000-0000-7000-8000-000000000003';

Channel channel() {
  return Channel.fromJson(<String, Object?>{
    'channelId': kChannelId,
    'serverId': kServerId,
    'name': '闲聊',
    'topic': 'Voice and chat',
    'visibility': 'public',
    'passwordRequired': false,
    'whitelistEnabled': false,
    'maxMembers': 50,
    'createdBy': '019a0000-0000-7000-8000-000000000001',
    'createdAt': '2026-12-25T08:00:00.000000000Z',
    'updatedAt': '2026-12-25T08:05:00.000000000Z',
  });
}

Map<String, Object?> messageJson({
  required String id,
  required String content,
  required String sender,
  required String createdAt,
}) {
  return loadExampleJson('message')
    ..['messageId'] = id
    ..['content'] = content
    ..['senderDisplayName'] = sender
    ..['createdAt'] = createdAt;
}

void main() {
  testWidgets('按内容与发送者过滤并提示空结果', (WidgetTester tester) async {
    final List<Map<String, Object?>> messages = <Map<String, Object?>>[
      messageJson(
        id: '019a0000-0000-7000-8000-0000000000b1',
        content: '早上好',
        sender: '小明',
        createdAt: '2026-12-26T00:00:00.000000000Z',
      ),
      messageJson(
        id: '019a0000-0000-7000-8000-0000000000b2',
        content: '午饭吃什么',
        sender: '小红',
        createdAt: '2026-12-26T01:00:00.000000000Z',
      ),
      messageJson(
        id: '019a0000-0000-7000-8000-0000000000b3',
        content: '晚安',
        sender: '小明',
        createdAt: '2026-12-26T02:00:00.000000000Z',
      ),
    ];
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.method == 'GET' &&
            request.uri.path == '/v1/channels/$kChannelId/messages') {
          return jsonResponse(pageBody(messages));
        }
        return errorResponse('not_found', 'unexpected', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: ChannelPage(
          session: session,
          serverId: kServerId,
          channel: channel(),
          voiceGateway: FakeVoiceGateway.new,
          voiceSoundPlayer: SilentVoiceSoundPlayer(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('chat-search-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('3 条'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('chat-search-field')), '小明');
    await tester.pumpAndSettle();

    expect(find.text('2 条'), findsOneWidget);
    expect(
      find.byKey(const Key('message-019a0000-0000-7000-8000-0000000000b1')),
      findsOneWidget,
    );
    expect(
      find.byKey(const Key('message-019a0000-0000-7000-8000-0000000000b2')),
      findsNothing,
    );
    expect(
      find.byKey(const Key('message-019a0000-0000-7000-8000-0000000000b3')),
      findsOneWidget,
    );

    await tester.enterText(find.byKey(const Key('chat-search-field')), '不存在');
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('chat-search-empty')), findsOneWidget);
    expect(find.text('0 条'), findsOneWidget);

    await tester.tap(find.byKey(const Key('chat-search-toggle')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('chat-search-field')), findsNothing);
    expect(
      find.byKey(const Key('message-019a0000-0000-7000-8000-0000000000b2')),
      findsOneWidget,
    );
  });

  testWidgets('点击他人消息打开公开资料弹窗', (WidgetTester tester) async {
    const String otherUser = '019a0000-0000-7000-8000-000000000012';
    const String messageId = '019a0000-0000-7000-8000-0000000000c1';
    final Map<String, Object?> message = messageJson(
      id: messageId,
      content: '你好',
      sender: 'Bob',
      createdAt: '2026-12-26T03:00:00.000000000Z',
    )..['senderId'] = otherUser;
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.method == 'GET' &&
            request.uri.path == '/v1/channels/$kChannelId/messages') {
          return jsonResponse(pageBody(<Object?>[message]));
        }
        if (request.uri.path == '/v1/users/$otherUser/profile') {
          final Map<String, Object?> profile =
              Map<String, Object?>.from(loadExampleJson('profile'));
          profile['userId'] = otherUser;
          profile['displayName'] = 'Bob';
          profile['bio'] = 'Chat member';
          return jsonResponse(profile);
        }
        return errorResponse('not_found', 'unexpected', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: ChannelPage(
          session: session,
          serverId: kServerId,
          channel: channel(),
          voiceGateway: FakeVoiceGateway.new,
          voiceSoundPlayer: SilentVoiceSoundPlayer(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('message-$messageId')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('member-profile-dialog')), findsOneWidget);
    expect(find.byKey(const Key('member-profile-name')), findsOneWidget);
    expect(find.text('Chat member'), findsOneWidget);

    await tester.tap(find.byKey(const Key('member-profile-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('member-profile-dialog')), findsNothing);
  });

  testWidgets('频道成员列表可打开成员公开资料', (WidgetTester tester) async {
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.method == 'GET' &&
            request.uri.path == '/v1/channels/$kChannelId/messages') {
          return jsonResponse(pageBody(<Object?>[]));
        }
        if (request.method == 'GET' &&
            request.uri.path == '/v1/channels/$kChannelId/members') {
          return jsonResponse(pageBody(<Object?>[loadExampleJson('member')]));
        }
        if (request.uri.path ==
            '/v1/users/019a0000-0000-7000-8000-000000000001/profile') {
          return jsonResponse(loadExampleJson('profile'));
        }
        return errorResponse('not_found', 'unexpected', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    tester.view.physicalSize = const Size(1200, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: ChannelPage(
          session: session,
          serverId: kServerId,
          channel: channel(),
          voiceGateway: FakeVoiceGateway.new,
          voiceSoundPlayer: SilentVoiceSoundPlayer(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('channel-members-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alice'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('member-profile-dialog')), findsOneWidget);
    expect(find.byKey(const Key('member-profile-name')), findsOneWidget);
  });
}
