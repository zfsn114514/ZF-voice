import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/features/auth/auth_api.dart';
import 'package:zfvoice_client/features/auth/auth_controller.dart';
import 'package:zfvoice_client/features/auth/auth_models.dart';
import 'package:zfvoice_client/features/auth/token_store.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);
  final http.Response Function(http.Request request) handler;
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final http.Request req = http.Request(request.method, request.url);
    req.headers.addAll(request.headers);
    final http.Response response = handler(req);
    return Future.value(http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
    ));
  }

  @override
  void close() => closed = true;
}

http.Response _resp(Object? body, [int status = 200]) => http.Response.bytes(
      Uint8List.fromList(utf8.encode(jsonEncode(body))),
      status,
      headers: <String, String>{'Content-Type': 'application/json'},
    );

http.Response _okSession() => _resp(<String, Object?>{
      'token': 'client-token-abc',
      'expiresAt': '2099-01-01T00:00:00Z',
      'user': <String, Object?>{
        'id': 'u1',
        'username': 'alice',
        'displayName': 'Alice',
        'role': 'user',
      },
    });

void main() {
  group('令牌生命周期（任务 16 / AC-05 / 隐私）', () {
    test('MemoryTokenStore 保存 / 读取 / 清除', () async {
      final MemoryTokenStore store = MemoryTokenStore();
      expect(await store.read(), isNull);
      const AuthSession session = AuthSession(
        token: 't',
        user: AuthUser(id: 'u', username: 'n', displayName: 'N', role: AuthRole.user),
      );
      await store.save(session);
      final AuthSession? restored = await store.read();
      expect(restored?.token, 't');
      await store.clear();
      expect(await store.read(), isNull);
    });

    test('控制器启动 restore 后恢复会话，重启免登录', () async {
      final MemoryTokenStore store = MemoryTokenStore();
      const AuthSession existing = AuthSession(
        token: 'persisted',
        user: AuthUser(id: 'u', username: 'n', displayName: 'N', role: AuthRole.user),
      );
      await store.save(existing);
      final AuthController controller = AuthController(
        api: AuthApi(client: _FakeClient((_) => _okSession()), controlPlaneBaseUrl: 'https://mirror.test', siteBaseUrl: 'https://site.test'),
        tokenStore: store,
      );
      await controller.restore();
      expect(controller.isAuthenticated, isTrue);
      expect(controller.token, 'persisted');
    });
  });

  group('登录 / 注册 / 游客（任务 17/19 / AC-04/05/09）', () {
    test('登录成功写入安全存储并进入会话', () async {
      final List<String> paths = <String>[];
      final AuthApi api = AuthApi(
        client: _FakeClient((http.Request req) {
          paths.add(req.url.path);
          return _okSession();
        }),
        controlPlaneBaseUrl: 'https://mirror.test',
        siteBaseUrl: 'https://site.test',
      );
      final AuthController controller = AuthController(api: api, tokenStore: MemoryTokenStore());
      final bool ok = await controller.login(username: 'alice', password: 'pw');
      expect(ok, isTrue);
      expect(controller.isAuthenticated, isTrue);
      expect(paths, contains('/v1/auth/login'));
      expect(controller.session, isNotNull);
    });

    test('注册调用镜像 register 端点（客户端不读 registrationOpen 开关）', () async {
      final List<String> paths = <String>[];
      final AuthApi api = AuthApi(
        client: _FakeClient((http.Request req) {
          paths.add(req.url.path);
          return _okSession();
        }),
        controlPlaneBaseUrl: 'https://mirror.test',
        siteBaseUrl: 'https://site.test',
      );
      final AuthController controller = AuthController(api: api, tokenStore: MemoryTokenStore());
      final bool ok = await controller.register(
        username: 'bob',
        displayName: 'Bob',
        password: 'pw2',
      );
      expect(ok, isTrue);
      expect(paths, contains('/v1/auth/register'));
      expect(controller.isAuthenticated, isTrue);
    });

    test('游客进入调用 /v1/auth/guest，角色为 guest', () async {
      final AuthApi api = AuthApi(
        client: _FakeClient((http.Request req) {
          expect(req.url.path, '/v1/auth/guest');
          return _resp(<String, Object?>{
            'token': 'guest-token',
            'user': <String, Object?>{
              'id': 'g1',
              'username': 'guest',
              'displayName': '访客',
              'role': 'guest',
            },
          });
        }),
        controlPlaneBaseUrl: 'https://mirror.test',
        siteBaseUrl: 'https://site.test',
      );
      final AuthController controller = AuthController(api: api, tokenStore: MemoryTokenStore());
      final bool ok = await controller.guest();
      expect(ok, isTrue, reason: controller.errorText);
      expect(controller.isGuest, isTrue);
    });
  });

  group('401 踢出（任务 21 / AC-07）', () {
    test('登录后接口 401 → 清会话回到未登录态，本地缓存不丢', () async {
      final AuthApi api = AuthApi(
        client: _FakeClient((_) => _resp(<String, Object?>{'code': 'unauthorized'}, 401)),
        controlPlaneBaseUrl: 'https://mirror.test',
        siteBaseUrl: 'https://site.test',
      );
      final MemoryTokenStore store = MemoryTokenStore();
      final AuthController controller = AuthController(api: api, tokenStore: store);
      await store.save(const AuthSession(
        token: 'old',
        user: AuthUser(id: 'u', username: 'n', displayName: 'N', role: AuthRole.user),
      ));
      await controller.restore();
      expect(controller.isAuthenticated, isTrue);

      controller.reportUnauthorized();
      expect(controller.isAuthenticated, isFalse);
      expect(await store.read(), isNull);
    });

    test('登录收到 401 直接失败，不残留会话', () async {
      final AuthApi api = AuthApi(
        client: _FakeClient((_) => _resp(<String, Object?>{'code': 'unauthorized'}, 401)),
        controlPlaneBaseUrl: 'https://mirror.test',
        siteBaseUrl: 'https://site.test',
      );
      final AuthController controller = AuthController(api: api, tokenStore: MemoryTokenStore());
      final bool ok = await controller.login(username: 'x', password: 'y');
      expect(ok, isFalse);
      expect(controller.isAuthenticated, isFalse);
      expect(controller.errorText, contains('重新登录'));
    });
  });

  group('本机会话凭证（M1）', () {
    test('登录后后台获取 localSession，仅存内存不落盘，401 时清空', () async {
      final MemoryTokenStore store = MemoryTokenStore();
      final List<String> paths = <String>[];
      final AuthApi api = AuthApi(
        client: _FakeClient((http.Request req) {
          paths.add(req.url.path);
          if (req.url.path == '/api/voice/me') {
            expect(req.headers['Authorization'], 'Bearer client-token-abc');
            return _resp(<String, Object?>{
              'ok': true,
              'localSession': 'signed-local-jwt',
            });
          }
          return _okSession();
        }),
        controlPlaneBaseUrl: 'https://mirror.test',
        siteBaseUrl: 'https://site.test',
      );
      final AuthController controller = AuthController(api: api, tokenStore: store);
      expect(await controller.login(username: 'alice', password: 'pw'), isTrue);
      for (int i = 0; i < 20 && controller.localSession == null; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(controller.localSession, 'signed-local-jwt');
      expect(paths, contains('/api/voice/me'));
      final AuthSession? persisted = await store.read();
      expect(persisted, isNotNull);
      expect(jsonEncode(persisted!.toJson()), isNot(contains('signed-local-jwt')));
      controller.reportUnauthorized();
      expect(controller.localSession, isNull);
    });
  });
}
