import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/app.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';

import '../state/controller_test_support.dart';

const String kServerId = '019a0000-0000-7000-8000-000000000003';
const String kChannelId = '019a0000-0000-7000-8000-000000000004';

/// 按路径返回契约示例的路由表。
SendHandler router({
  Map<String, Object?>? serversPage,
  int serversStatus = 200,
}) {
  return (ApiHttpRequest request) {
    final String path = request.uri.path;
    if (path == '/v1/auth/login') {
      return jsonResponse(loadExampleJson('auth'));
    }
if (path == '/v1/auth/logout') {
      return jsonResponse(<String, Object?>{});
    }
    if (path == '/v1/servers/mine') {
      return jsonResponse(pageBody(<Object?>[]));
    }
    if (path == '/v1/servers' && request.method == 'GET') {
      return jsonResponse(
        serversPage ?? pageBody(<Object?>[loadExampleJson('serverSummary')]),
        statusCode: serversStatus,
      );
    }
    if (path == '/v1/servers/$kServerId') {
      if (request.method == 'DELETE') {
        return jsonResponse(<String, Object?>{});
      }
      return jsonResponse(loadExampleJson('server'));
    }
    if (path == '/v1/servers/$kServerId/channels') {
      return jsonResponse(pageBody(<Object?>[loadExampleJson('channel')]));
    }
    if (path == '/v1/servers/$kServerId/members') {
      return jsonResponse(pageBody(<Object?>[loadExampleJson('member')]));
    }
    if (path == '/v1/channels/$kChannelId/whitelist') {
      return jsonResponse(<String, Object?>{
        'channelId': kChannelId,
        'userIds': <String>[],
      });
    }
    if (path == '/v1/channels/$kChannelId/messages') {
      if (request.method == 'POST') {
        return jsonResponse(loadExampleJson('message'));
      }
      return jsonResponse(pageBody(<Object?>[loadExampleJson('message')]));
    }
    if (path == '/v1/livestreams') {
      return jsonResponse(pageBody(<Object?>[]));
    }
    if (path == '/v1/users/me/profile') {
      return jsonResponse(loadExampleJson('profile'));
    }
    return errorResponse('not_found', 'unexpected path $path', statusCode: 404);
  };
}

Future<void> login(WidgetTester tester) async {
  await tester.enterText(find.byKey(const Key('auth-username')), 'alice_01');
  await tester.enterText(
    find.byKey(const Key('auth-password')),
    'correct-horse-battery',
  );
  await tester.tap(find.byKey(const Key('auth-submit')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('登录 → 服务器 → 频道 → 聊天主流程', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();

    expect(find.text('登录'), findsWidgets);

    await login(tester);

    expect(find.text("Alice's Voice Server"), findsOneWidget);

    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();
    expect(find.text('general'), findsOneWidget);

    await tester.tap(find.text('general'));
    await tester.pumpAndSettle();
    expect(find.text('Hello from Windows!'), findsOneWidget);
    expect(find.byKey(const Key('delete-attachment-button')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('message-input')), '新消息');
    await tester.tap(find.byKey(const Key('send-message-button')));
    await tester.pumpAndSettle();

    expect(find.text('新消息'), findsNothing, reason: '发送成功后清空输入框');
    expect(find.text('Hello from Windows!'), findsWidgets);
  });

  testWidgets('界面不展示会话令牌', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    expect(find.textContaining(kExampleSessionToken), findsNothing);
    expect(client.sessionStore.current, isNotNull);
  });

  testWidgets('服务器列表空态', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(
      onSend: router(serversPage: pageBody(<Object?>[])),
    );

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    expect(find.text('暂无公开服务器'), findsOneWidget);
  });

  testWidgets('服务器列表错误态可重试', (WidgetTester tester) async {
    bool failOnce = true;
    final ControlPlaneClient client = buildTestClient(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers' && failOnce) {
          failOnce = false;
          return errorResponse(
            'service_unavailable',
            'upstream unavailable',
            statusCode: 503,
          );
        }
        return router()(request);
      },
    );

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    expect(find.text('upstream unavailable'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();

    expect(find.text("Alice's Voice Server"), findsOneWidget);
  });

  testWidgets('发送失败保留输入并可就地重试', (WidgetTester tester) async {
    bool failNextPost = true;
    final List<String?> keys = <String?>[];
    final ControlPlaneClient client = buildTestClient(
      onSend: (ApiHttpRequest request) {
        final bool isPost =
            request.uri.path == '/v1/channels/$kChannelId/messages' &&
                request.method == 'POST';
        if (isPost) {
          keys.add(request.headers[ContractHeaders.idempotencyKey]);
          if (failNextPost) {
            failNextPost = false;
            return errorResponse(
              'service_unavailable',
              'post failed',
              statusCode: 503,
            );
          }
        }
        return router()(request);
      },
    );

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();
    await tester.tap(find.text('general'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('message-input')), '离线草稿');
    await tester.tap(find.byKey(const Key('send-message-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('chat-action-error')), findsOneWidget);
    expect(find.text('离线草稿'), findsOneWidget, reason: '失败时不清空输入框');

    await tester.tap(find.byKey(const Key('retry-send-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('chat-action-error')), findsNothing);
    expect(find.byKey(const Key('retry-send-button')), findsNothing);
    expect(find.text('离线草稿'), findsNothing, reason: '重试成功后输入框被清空');
    expect(keys, hasLength(2));
    expect(keys[0], keys[1], reason: '重试复用同一幂等键');
  });

  testWidgets('消息列表展示发送时间', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();
    await tester.tap(find.text('general'));
    await tester.pumpAndSettle();

    expect(
      find.byWidgetPredicate(
        (Widget widget) =>
            widget.key is ValueKey<String> &&
            (widget.key! as ValueKey<String>).value.startsWith('message-time-'),
      ),
      findsWidgets,
    );
  });

  testWidgets('长按消息可复制正文', (WidgetTester tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final ControlPlaneClient client = buildTestClient(onSend: router());
    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();
    await tester.tap(find.text('general'));
    await tester.pumpAndSettle();

    final Finder messageTile = find.byType(ListTile).first;
    expect(messageTile, findsOneWidget);
    await tester.longPress(messageTile);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('message-copy')), findsOneWidget);

    await tester.tap(find.byKey(const Key('message-copy')));
    await tester.pumpAndSettle();

    expect(copied, isNotNull);
    expect(copied, isNotEmpty);
    expect(find.text('消息已复制'), findsOneWidget);
  });

  testWidgets('服务器列表可搜索并提示无匹配', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());
    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    expect(find.text("Alice's Voice Server"), findsOneWidget);

    await tester.enterText(find.byKey(const Key('servers-search')), '不存在');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('servers-no-match')), findsOneWidget);
    expect(find.text("Alice's Voice Server"), findsNothing);

    await tester.enterText(find.byKey(const Key('servers-search')), 'alice');
    await tester.pumpAndSettle();
    expect(find.text("Alice's Voice Server"), findsOneWidget);
  });

  testWidgets('发送新消息后回到最新位置', (WidgetTester tester) async {
    final Map<String, Object?> base = loadExampleJson('message');
    final List<Map<String, Object?>> messages = <Map<String, Object?>>[
      for (int i = 0; i < 30; i++)
        Map<String, Object?>.from(base)
          ..['messageId'] =
              '019a0000-0000-7000-8000-0000000000${i.toRadixString(16).padLeft(2, '0')}'
          ..['content'] = '历史消息 $i',
    ];
    final ControlPlaneClient client = buildTestClient(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/channels/$kChannelId/messages' &&
            request.method == 'GET') {
          return jsonResponse(pageBody(<Object?>[base, ...messages]));
        }
        if (request.uri.path == '/v1/channels/$kChannelId/messages' &&
            request.method == 'POST') {
          final Map<String, Object?> body =
              (jsonDecode(utf8.decode(request.bodyBytes!))
                      as Map<Object?, Object?>)
                  .cast<String, Object?>();
          return jsonResponse(<String, Object?>{
            ...base,
            'messageId': '019a0000-0000-7000-8000-0000000000ff',
            'content': body['content'],
          });
        }
        return router()(request);
      },
    );

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);
    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();
    await tester.tap(find.text('general'));
    await tester.pumpAndSettle();

    // 向下滚动查看较早消息。
    await tester.drag(find.byType(ListView).first, const Offset(0, -1200));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('message-input')), '最新消息');
    await tester.tap(find.byKey(const Key('send-message-button')));
    await tester.pumpAndSettle();

    final ListView list =
        tester.widget<ListView>(find.byKey(const Key('messages-list')));
    expect(list.controller!.offset, lessThan(1));
    expect(find.text('最新消息'), findsOneWidget);
  });

  testWidgets('服务器详情展示信息并可编辑与删除', (WidgetTester tester) async {
    int patches = 0;
    int deletes = 0;
    final ControlPlaneClient client = buildTestClient(
      onSend: (ApiHttpRequest request) {
        final String path = request.uri.path;
        if (path == '/v1/servers/$kServerId' && request.method == 'PATCH') {
          patches++;
          return jsonResponse(loadExampleJson('server'));
        }
        if (path == '/v1/servers/$kServerId' && request.method == 'DELETE') {
          deletes++;
          return jsonResponse(<String, Object?>{});
        }
        return router()(request);
      },
    );

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);
    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('server-info-name')), findsOneWidget);
    expect(find.byKey(const Key('server-info-meta')), findsOneWidget);

    await tester.tap(find.byKey(const Key('server-edit')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('server-edit-description')),
      '新的简介',
    );
    await tester.tap(find.byKey(const Key('server-edit-save')));
    await tester.pumpAndSettle();
    expect(patches, 1);
    expect(find.text('服务器信息已更新'), findsOneWidget);

    await tester.tap(find.byKey(const Key('server-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('server-delete-confirm')));
    await tester.pumpAndSettle();

    expect(deletes, 1);
    expect(find.byKey(const Key('channels-search')), findsNothing);
  });

  testWidgets('登录失效后回到登录页', (WidgetTester tester) async {
    final InMemorySessionStore store = InMemorySessionStore();
    await seedSession(store);
    final ControlPlaneClient client = buildTestClient(
      onSend: (ApiHttpRequest request) {
        if (request.uri.path == '/v1/servers') {
          return errorResponse('expired', 'session expired', statusCode: 401);
        }
        return router()(request);
      },
      sessionStore: store,
    );

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('auth-submit')), findsOneWidget);
    expect(store.current, isNull);
  });

  testWidgets('频道菜单可打开频道设置页', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('channel-menu-$kChannelId')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('频道设置'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('channel-settings-page')), findsOneWidget);
    expect(find.text('基本设置'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('白名单'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('白名单'), findsOneWidget);
  });

  testWidgets('频道列表可搜索并提示无匹配', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('channel-$kChannelId')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('channels-search')), 'zzz');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('channels-no-match')), findsOneWidget);
    expect(find.byKey(const Key('channel-$kChannelId')), findsNothing);

    await tester.enterText(find.byKey(const Key('channels-search')), 'general');
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('channel-$kChannelId')), findsOneWidget);
  });

  testWidgets('服务器详情可打开成员管理页', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    await tester.tap(find.text("Alice's Voice Server"));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('server-members-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('server-members-page')), findsOneWidget);
    expect(find.text('成员管理'), findsOneWidget);
    expect(find.text('Alice'), findsOneWidget);
  });

  testWidgets('退出登录需要二次确认', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    await tester.tap(find.byKey(const Key('logout-button')));
    await tester.pumpAndSettle();
    expect(find.text('退出后将清除本机会话，需要重新登录才能继续使用。'), findsOneWidget);

    await tester.tap(find.byKey(const Key('logout-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('logout-button')), findsOneWidget);
    expect(find.text('登录'), findsNothing);

    await tester.tap(find.byKey(const Key('logout-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('logout-confirm')));
    await tester.pumpAndSettle();

    expect(find.text('登录'), findsWidgets);
    expect(find.byKey(const Key('logout-button')), findsNothing);
  });

  testWidgets('帮助入口只在点击后打开帮助页', (WidgetTester tester) async {
    final ControlPlaneClient client = buildTestClient(onSend: router());

    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    expect(find.byKey(const Key('help-page')), findsNothing);

    await tester.tap(find.byKey(const Key('help-button')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('help-page')), findsOneWidget);
    expect(find.text('ZFVoice 使用帮助'), findsOneWidget);
    expect(find.text('账户与资料'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('屏幕共享'),
      240,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('屏幕共享'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('help-page')), findsNothing);
  });

  testWidgets('宽屏使用侧栏导航', (WidgetTester tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1400, 900);

    final ControlPlaneClient client = buildTestClient(onSend: router());
    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets('窄屏使用底部导航', (WidgetTester tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(500, 900);

    final ControlPlaneClient client = buildTestClient(onSend: router());
    await tester.pumpWidget(ZFVoiceApp(client: client));
    await tester.pumpAndSettle();
    await login(tester);

    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);
  });

  testWidgets('未注入基址时显示配置引导页', (WidgetTester tester) async {
    await tester.pumpWidget(const ZFVoiceApp());
    await tester.pumpAndSettle();

    expect(find.text('未配置控制平面'), findsOneWidget);
    expect(find.textContaining('业务界面暂不可用'), findsOneWidget);
    expect(find.textContaining('ZFVOICE_API_BASE_URL'), findsOneWidget);
  });
}
