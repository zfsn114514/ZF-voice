import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/app/ui_localizations.dart';
import 'package:zfvoice_client/design/theme.dart';
import 'package:zfvoice_client/features/auth/auth_api.dart';
import 'package:zfvoice_client/features/auth/auth_controller.dart';
import 'package:zfvoice_client/features/auth/auth_models.dart';
import 'package:zfvoice_client/features/auth/token_store.dart';
import 'package:zfvoice_client/features/channels/channel_models.dart';
import 'package:zfvoice_client/app/app_shell.dart';

AuthController _controller(MemoryTokenStore store) => AuthController(
      api: AuthApi(controlPlaneBaseUrl: 'https://mirror.test', siteBaseUrl: 'https://site.test'),
      tokenStore: store,
    );

void main() {
  testWidgets('未登录：频道灰态，从频道抽屉点频道只弹登录不发起连接（AC-02/03）', (tester) async {
    final AuthController auth = _controller(MemoryTokenStore());
    const List<ChannelSummary> channels = <ChannelSummary>[
      ChannelSummary(id: 'c1', name: '综合频道', onlineCount: 3),
      ChannelSummary(id: 'c2', name: '私密频道', onlineCount: 1, needPassword: true),
    ];
    bool loginEntryCalled = false;
    bool channelTapCalled = false;

    await tester.pumpWidget(MaterialApp(
      theme: ZFTheme.dark(),
      localizationsDelegates: const <LocalizationsDelegate<Object>>[
        ZfUiLocalizations.delegate,
      ],
      home: AppShell(
        auth: auth,
        channels: channels,
        onLoginEntry: () => loginEntryCalled = true,
        onChannelTap: (_) => channelTapCalled = true,
      ),
    ));

    expect(find.text('登录'), findsOneWidget);
    expect(find.text('选择频道'), findsOneWidget);

    await tester.tap(find.text('选择频道'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('综合频道'), findsOneWidget);

    await tester.tap(find.text('综合频道'));
    await tester.pump();
    expect(loginEntryCalled, isTrue);
    expect(channelTapCalled, isFalse);
  });

  testWidgets('已登录：移动端从频道抽屉选频道触发进入回调', (tester) async {
    final MemoryTokenStore store = MemoryTokenStore();
    await store.save(const AuthSession(
      token: 't',
      user: AuthUser(id: 'u1', username: 'alice', displayName: 'Alice', role: AuthRole.user),
    ));
    final AuthController auth = _controller(store);
    await auth.restore();

    const List<ChannelSummary> channels = <ChannelSummary>[
      ChannelSummary(id: 'c1', name: '综合频道', onlineCount: 3),
    ];
    String? tapped;
    await tester.pumpWidget(MaterialApp(
      theme: ZFTheme.dark(),
      localizationsDelegates: const <LocalizationsDelegate<Object>>[
        ZfUiLocalizations.delegate,
      ],
      home: AppShell(
        auth: auth,
        channels: channels,
        onChannelTap: (ChannelSummary c) => tapped = c.id,
      ),
    ));

    expect(find.text('Alice'), findsOneWidget);
    await tester.tap(find.text('选择频道'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('综合频道'));
    await tester.pump();
    expect(tapped, 'c1');
  });

  testWidgets('宽屏桌面：语音优先三区布局，频道常驻侧栏，四项一级导航', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final MemoryTokenStore store = MemoryTokenStore();
    await store.save(const AuthSession(
      token: 't',
      user: AuthUser(id: 'u1', username: 'alice', displayName: 'Alice', role: AuthRole.user),
    ));
    final AuthController auth = _controller(store);
    await auth.restore();

    const List<ChannelSummary> channels = <ChannelSummary>[
      ChannelSummary(id: 'c1', name: '综合频道', onlineCount: 3),
    ];
    String? tapped;
    await tester.pumpWidget(MaterialApp(
      theme: ZFTheme.dark(),
      localizationsDelegates: const <LocalizationsDelegate<Object>>[
        ZfUiLocalizations.delegate,
      ],
      home: AppShell(
        auth: auth,
        channels: channels,
        onChannelTap: (ChannelSummary c) => tapped = c.id,
      ),
    ));

    expect(find.text('语音'), findsOneWidget);
    expect(find.text('聊天'), findsOneWidget);
    expect(find.text('直播'), findsOneWidget);
    expect(find.text('我的'), findsOneWidget);
    expect(find.text('频道'), findsOneWidget);
    expect(find.text('综合频道'), findsOneWidget);
    expect(find.text('选择频道'), findsNothing);

    await tester.tap(find.text('综合频道'));
    await tester.pump();
    expect(tapped, 'c1');
  });
}
