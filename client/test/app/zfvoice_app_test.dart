import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/app/zfvoice_app.dart';
import 'package:zfvoice_client/features/auth/auth_api.dart';
import 'package:zfvoice_client/features/auth/auth_controller.dart';
import 'package:zfvoice_client/features/auth/auth_models.dart';
import 'package:zfvoice_client/features/auth/token_store.dart';
import 'package:zfvoice_client/features/bootstrap/bootstrap_api.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);
  final http.Response Function(http.Request request) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final http.Request req = http.Request(request.method, request.url)
      ..headers.addAll(request.headers);
    final http.Response response = handler(req);
    return Future.value(http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
    ));
  }

  @override
  void close() {}
}

http.Response _resp(Object? body, [int status = 200]) => http.Response.bytes(
      Uint8List.fromList(utf8.encode(jsonEncode(body))),
      status,
      headers: const <String, String>{'Content-Type': 'application/json'},
    );

Map<String, Object?> _bootstrapBody() => <String, Object?>{
      'user': null,
      'channels': <Object?>[
        <String, Object?>{'id': 'c1', 'name': '综合频道', 'online': 3, 'visibility': 'public'},
      ],
    };

void main() {
  testWidgets('冷启动无登录墙：主界面 + 灰态频道 + 登录入口；点频道只弹面板不连接', (tester) async {
    final MemoryTokenStore store = MemoryTokenStore();
    final AuthApi authApi = AuthApi(
      client: _FakeClient((_) => _resp(<String, Object?>{})),
      controlPlaneBaseUrl: 'https://mirror.test',
      siteBaseUrl: 'https://site.test',
    );
    final AuthController auth = AuthController(api: authApi, tokenStore: store);
    final BootstrapApi bootstrapApi = BootstrapApi(
      client: _FakeClient((_) => _resp(_bootstrapBody())),
      siteBaseUrl: 'https://site.test',
    );

    await tester.pumpWidget(ZFVoiceApp(authController: auth, bootstrapApi: bootstrapApi));
    await tester.pump();

    // 主界面直达，未登录显示登录入口与频道胶囊（语音优先首页）。
    expect(find.text('登录'), findsOneWidget);
    expect(find.text('选择频道'), findsOneWidget);
    expect(auth.isAuthenticated, isFalse);

    // 点频道胶囊 → 抽屉中点灰态频道 → 弹内部登录面板（游客进入按钮可见），不发起连接。
    await tester.tap(find.text('选择频道'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('综合频道'), findsOneWidget);
    await tester.tap(find.text('综合频道'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('游客进入'), findsOneWidget);
  });

  testWidgets('已登录会话从安全存储恢复，重启免登录', (tester) async {
    final MemoryTokenStore store = MemoryTokenStore();
    await store.save(const AuthSession(
      token: 'persisted',
      user: AuthUser(id: 'u1', username: 'alice', displayName: 'Alice', role: AuthRole.user),
    ));
    final AuthApi authApi = AuthApi(
      client: _FakeClient((_) => _resp(<String, Object?>{})),
      controlPlaneBaseUrl: 'https://mirror.test',
      siteBaseUrl: 'https://site.test',
    );
    final AuthController auth = AuthController(api: authApi, tokenStore: store);
    final BootstrapApi bootstrapApi = BootstrapApi(
      client: _FakeClient((_) => _resp(_bootstrapBody())),
      siteBaseUrl: 'https://site.test',
    );

    await tester.pumpWidget(ZFVoiceApp(authController: auth, bootstrapApi: bootstrapApi));
    await tester.pump();

    expect(auth.isAuthenticated, isTrue);
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('登录'), findsNothing);
  });

  testWidgets('宽屏桌面窗口（≥900）：侧栏与主页面正常渲染，设置弹层内容可见且无异常', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AuthApi authApi = AuthApi(
      client: _FakeClient((_) => _resp(<String, Object?>{})),
      controlPlaneBaseUrl: 'https://mirror.test',
      siteBaseUrl: 'https://site.test',
    );
    final AuthController auth = AuthController(api: authApi, tokenStore: MemoryTokenStore());
    final BootstrapApi bootstrapApi = BootstrapApi(
      client: _FakeClient((_) => _resp(_bootstrapBody())),
      siteBaseUrl: 'https://site.test',
    );

    await tester.pumpWidget(ZFVoiceApp(authController: auth, bootstrapApi: bootstrapApi));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 缺 UiLocalizations / ViewScope 时侧栏会抛错，整页退化为灰块。
    expect(tester.takeException(), isNull);
    expect(find.text('语音'), findsOneWidget);
    expect(find.text('频道'), findsWidgets);
    expect(find.text('聊天'), findsWidgets);
    expect(find.text('综合频道'), findsOneWidget);

    // 标题栏「我的 / 设置」弹层：内容（账号 / 外观分区）必须渲染出来，而非空白卡片。
    await tester.tap(find.byTooltip('我的 / 设置'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);
    expect(find.text('账号'), findsWidgets);
    expect(find.text('外观（FlClash 风格）'), findsOneWidget);
  });
}
