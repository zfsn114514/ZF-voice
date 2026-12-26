import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';

import 'test_support.dart';

const String _token = 'opaque-session-token-example-0123456789abcdef';
const String _userId = '019a0000-0000-7000-8000-000000000002';
const String _serverId = '019a0000-0000-7000-8000-000000000003';
const String _channelId = '019a0000-0000-7000-8000-000000000004';
const String _messageId = '019a0000-0000-7000-8000-000000000005';
const String _attachmentId = '019a0000-0000-7000-8000-000000000006';
const String _livestreamId = '019a0000-0000-7000-8000-000000000008';
const String _requestId = '019a0000-0000-7000-8000-000000000009';
const String _sessionId = '019a0000-0000-7000-8000-000000000002';
const String _otherSessionId = '019a0000-0000-7000-8000-0000000000a2';
const String _hostToken = 'host-token-example-0123456789abcdef';
const String _enrollmentToken = 'enrollment-token-example-0123456789abcdef';
const String _sha = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

Map<String, Object?> _page(Object? item) => <String, Object?>{
      'items': <Object?>[item],
      'nextCursor': null,
      'hasMore': false,
    };

Map<String, Object?> _emptyPage() => <String, Object?>{
      'items': <Object?>[],
      'nextCursor': null,
      'hasMore': false,
    };

void expectFailureCode<T>(Result<T> result, String expectedCode) {
  if (result is ResultSuccess<T>) {
    fail('期望失败（$expectedCode），实际成功');
  }
  final ResultFailure<T> failure = result as ResultFailure<T>;
  expect(failure.error.code, expectedCode, reason: failure.error.message);
}

void expectSuccess<T>(Result<T> result, String label) {
  if (result is ResultFailure<T>) {
    fail('$label 期望成功，实际失败: ${result.error.code} ${result.error.message}');
  }
  expect(result.isSuccess, isTrue, reason: label);
}

Map<String, ApiHttpResponse> _cannedRoutes() {
  final Map<String, Object?> auth = loadExampleJson('auth');
  final Map<String, Object?> user = loadExampleJson('user');
  final Map<String, Object?> session = loadExampleJson('session');
  final Map<String, Object?> oauth = loadExampleJson('oauth');
  final Map<String, Object?> oauthStart = loadExampleJson('oauthStart');
  final Map<String, Object?> oauthCallback = loadExampleJson('oauthCallback');
  final Map<String, Object?> server = loadExampleJson('server');
  final Map<String, Object?> serverSummary = loadExampleJson('serverSummary');
  final Map<String, Object?> serverEnrollment = loadExampleJson('serverEnrollment');
  final Map<String, Object?> serverHostEnrollment = loadExampleJson('serverHostEnrollment');
  final Map<String, Object?> hostTokenRotation = loadExampleJson('hostTokenRotation');
  final Map<String, Object?> heartbeatResult = loadExampleJson('heartbeatResult');
  final Map<String, Object?> channel = loadExampleJson('channel');
  final Map<String, Object?> member = loadExampleJson('member');
  final Map<String, Object?> channelJoin = loadExampleJson('channelJoin');
  final Map<String, Object?> whitelist = loadExampleJson('whitelist');
  final Map<String, Object?> message = loadExampleJson('message');
  final Map<String, Object?> attachment = loadExampleJson('attachment');
  final Map<String, Object?> uploadAuthorization = loadExampleJson('uploadAuthorization');
  final Map<String, Object?> livekitToken = loadExampleJson('livekitToken');
  final Map<String, Object?> livestream = loadExampleJson('livestream');
  final Map<String, Object?> livestreamRequest = loadExampleJson('livestreamRequest');
  final Map<String, Object?> livestreamDecision = loadExampleJson('livestreamDecision');
  final Map<String, Object?> livestreamHeartbeat = loadExampleJson('livestreamHeartbeatResult');
  final Map<String, Object?> livestreamReport = loadExampleJson('livestreamReport');
  final Map<String, Object?> moderation = loadExampleJson('moderation');
  final Map<String, Object?> profile = loadExampleJson('profile');
  final ApiHttpResponse noContent = jsonResponse(null, statusCode: 204);

  return <String, ApiHttpResponse>{
    // 账户与会话（9）
    'POST /v1/auth/register': jsonResponse(auth, statusCode: 201),
    'POST /v1/auth/login': jsonResponse(auth),
    'POST /v1/auth/logout': noContent,
    'GET /v1/auth/me': jsonResponse(user),
    'POST /v1/auth/sessions/refresh': jsonResponse(auth),
    'GET /v1/auth/sessions': jsonResponse(_page(session)),
    'DELETE /v1/auth/sessions/{id}': noContent,
    'PATCH /v1/auth/password': noContent,
    'DELETE /v1/account': noContent,
    // OAuth（5）
    'POST /v1/auth/oauth/{provider}/start': jsonResponse(oauthStart),
    'POST /v1/auth/oauth/{provider}/callback': jsonResponse(oauthCallback),
    'GET /v1/auth/oauth/identities': jsonResponse(_page(oauth)),
    'POST /v1/auth/oauth/link': jsonResponse(user),
    'DELETE /v1/auth/oauth/{provider}': noContent,
    // 服务器（15）
    'GET /v1/servers': jsonResponse(_page(serverSummary)),
    'POST /v1/servers': jsonResponse(serverEnrollment, statusCode: 201),
    'POST /v1/servers/register': jsonResponse(serverHostEnrollment),
    'GET /v1/servers/{id}': jsonResponse(server),
    'PATCH /v1/servers/{id}': jsonResponse(server),
    'DELETE /v1/servers/{id}': noContent,
    'POST /v1/servers/{id}/rotate-host-token': jsonResponse(hostTokenRotation),
    'POST /v1/servers/{id}/heartbeat': jsonResponse(heartbeatResult),
    'GET /v1/servers/{id}/members': jsonResponse(_page(member)),
    'PATCH /v1/servers/{id}/members/{id}': jsonResponse(member),
    'DELETE /v1/servers/{id}/members/{id}': noContent,
    'POST /v1/servers/{id}/bans': jsonResponse(moderation, statusCode: 201),
    'DELETE /v1/servers/{id}/bans/{id}': noContent,
    'POST /v1/servers/{id}/mutes': jsonResponse(moderation, statusCode: 201),
    'DELETE /v1/servers/{id}/mutes/{id}': noContent,
    // 频道（9）
    'GET /v1/servers/{id}/channels': jsonResponse(_page(channel)),
    'POST /v1/servers/{id}/channels': jsonResponse(channel, statusCode: 201),
    'GET /v1/channels/{id}': jsonResponse(channel),
    'PATCH /v1/channels/{id}': jsonResponse(channel),
    'DELETE /v1/channels/{id}': noContent,
    'POST /v1/channels/{id}/join': jsonResponse(channelJoin),
    'GET /v1/channels/{id}/members': jsonResponse(_page(member)),
    'GET /v1/channels/{id}/whitelist': jsonResponse(whitelist),
    'PUT /v1/channels/{id}/whitelist': jsonResponse(whitelist),
    // LiveKit（1）
    'POST /v1/channels/{id}/livekit-token': jsonResponse(livekitToken),
    // 聊天（3）
    'GET /v1/channels/{id}/messages': jsonResponse(_page(message)),
    'POST /v1/channels/{id}/messages': jsonResponse(message, statusCode: 201),
    'DELETE /v1/channels/{id}/messages/{id}': noContent,
    // 附件控制平面（2）
    'POST /v1/channels/{id}/attachments/upload-authorization':
        jsonResponse(uploadAuthorization, statusCode: 201),
    'GET /v1/attachments/{id}': jsonResponse(attachment),
    // 直播（9）
    'GET /v1/livestreams': jsonResponse(_page(livestream)),
    'GET /v1/livestreams/{id}': jsonResponse(livestream),
    'POST /v1/servers/{id}/livestream-requests': jsonResponse(livestreamRequest, statusCode: 201),
    'GET /v1/servers/{id}/livestream-requests': jsonResponse(_page(livestreamRequest)),
    'POST /v1/servers/{id}/livestream-requests/{id}/decision': jsonResponse(livestreamDecision),
    'POST /v1/livestreams/{id}/heartbeat': jsonResponse(livestreamHeartbeat),
    'POST /v1/livestreams/{id}/end': noContent,
    'POST /v1/livestreams/{id}/viewer-token': jsonResponse(livekitToken),
    'POST /v1/livestreams/{id}/reports': jsonResponse(livestreamReport, statusCode: 201),
    // 资料（3）
    'GET /v1/users/me/profile': jsonResponse(profile),
    'PATCH /v1/users/me/profile': jsonResponse(profile),
    'GET /v1/users/{id}/profile': jsonResponse(profile),
  };
}

String _routeKey(ApiHttpRequest request) {
  // 该组测试使用带 `/profile` 前缀的 baseUrl，路由键按契约路径记录。
  String path = normalizePath(request.uri.path).replaceFirst(RegExp(r'^/profile(?=/v1/)'), '');
  path = path.replaceAllMapped(
    RegExp(r'/v1/auth/oauth/(google|github|steam)(/|$)'),
    (Match match) => '/v1/auth/oauth/{provider}${match.group(2)}',
  );
  return '${request.method} $path';
}

const Set<String> _idempotencyRequired = <String>{
  'POST /v1/auth/register',
  'POST /v1/auth/login',
  'POST /v1/auth/sessions/refresh',
  'POST /v1/auth/oauth/{provider}/start',
  'POST /v1/auth/oauth/{provider}/callback',
  'POST /v1/auth/oauth/link',
  'POST /v1/servers',
  'POST /v1/servers/register',
  'POST /v1/servers/{id}/rotate-host-token',
  'POST /v1/servers/{id}/bans',
  'POST /v1/servers/{id}/mutes',
  'POST /v1/servers/{id}/channels',
  'POST /v1/channels/{id}/join',
  'POST /v1/channels/{id}/livekit-token',
  'POST /v1/channels/{id}/messages',
  'POST /v1/channels/{id}/attachments/upload-authorization',
  'POST /v1/servers/{id}/livestream-requests',
  'POST /v1/servers/{id}/livestream-requests/{id}/decision',
  'POST /v1/livestreams/{id}/viewer-token',
  'POST /v1/livestreams/{id}/reports',
};

/// 契约中无需会话令牌的 public 端点。
const Set<String> _publicRoutes = <String>{
  'POST /v1/auth/register',
  'POST /v1/auth/login',
  'POST /v1/auth/oauth/{provider}/start',
  'POST /v1/auth/oauth/{provider}/callback',
  'GET /v1/servers',
  'GET /v1/servers/{id}',
  'GET /v1/livestreams',
  'GET /v1/livestreams/{id}',
};

void main() {
  group('传输与请求组装', () {
    test('public 端点不携带 Authorization，自动附加协议头与请求 ID', () async {
      final FakeTransport transport =
          FakeTransport(onSend: (_) => jsonResponse(loadExampleJson('page')));
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test/prefix/'),
        transport: transport,
      );

      final Result<Page<ServerSummary>> result =
          await client.servers.discover(cursor: 'eyJ2Ijo', limit: 2);
      expectSuccess(result, 'discover');

      final ApiHttpRequest request = transport.lastRequest;
      expect(request.method, 'GET');
      expect(request.uri.toString(), 'https://api.example.test/prefix/v1/servers?cursor=eyJ2Ijo&limit=2');
      expect(request.headers['Accept'], 'application/json');
      expect(request.headers['X-Protocol-Version'], '1');
      expect(isUuidV7(request.headers['X-Request-Id']!), isTrue);
      expect(request.headers.containsKey('Authorization'), isFalse);
      expect(request.headers.containsKey('Idempotency-Key'), isFalse);
      expect(request.headers.containsKey('Content-Type'), isFalse);
      expect(request.bodyBytes, isNull);

      final Page<ServerSummary> page = (result as ResultSuccess<Page<ServerSummary>>).value;
      expect(page.items.single.serverId, '019a0000-0000-7000-8000-000000000003');
      expect(page.hasMore, isFalse);

      client.close();
      expect(transport.closed, isTrue);
    });

    test('基址校验：仅 https 或回环 http，且不含凭据/查询串/片段', () {
      final FakeTransport transport = FakeTransport(onSend: (_) => jsonResponse(null));
      expect(
        () => ControlPlaneClient(baseUrl: Uri.parse('http://api.example.test'), transport: transport),
        throwsArgumentError,
      );
      expect(
        () => ControlPlaneClient(baseUrl: Uri.parse('https://user:pass@api.example.test'), transport: transport),
        throwsArgumentError,
      );
      expect(
        () => ControlPlaneClient(baseUrl: Uri.parse('https://api.example.test/?x=1'), transport: transport),
        throwsArgumentError,
      );
      expect(
        () => ControlPlaneClient(baseUrl: Uri.parse('https://api.example.test/#frag'), transport: transport),
        throwsArgumentError,
      );
      expect(
        () => ControlPlaneClient(baseUrl: Uri.parse('ftp://api.example.test'), transport: transport),
        throwsArgumentError,
      );

      final ControlPlaneClient loopback = ControlPlaneClient(
        baseUrl: Uri.parse('http://127.0.0.1:8787/'),
        transport: transport,
      );
      expect(loopback.baseUrl.toString(), 'http://127.0.0.1:8787');
      final ControlPlaneClient localhost = ControlPlaneClient(
        baseUrl: Uri.parse('http://localhost:8787/api/'),
        transport: transport,
      );
      expect(localhost.baseUrl.toString(), 'http://localhost:8787/api');
    });

    test('登录自动保存会话，后续请求携带 Bearer；幂等键为 UUIDv7', () async {
      final Map<String, Object?> auth = loadExampleJson('auth');
      // 示例会话的到期时间是固定日期，这里改成未来 1 小时，避免测试随时间失效。
      final Map<String, Object?> session =
          Map<String, Object?>.from(auth['session']! as Map)
            ..['expiresAt'] = DateTime.now()
                .toUtc()
                .add(const Duration(hours: 1))
                .toIso8601String();
      auth['session'] = session;
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String key = _routeKey(request);
          if (key == 'POST /v1/auth/login') {
            return jsonResponse(auth);
          }
          if (key == 'GET /v1/auth/me') {
            return jsonResponse(loadExampleJson('user'));
          }
          throw StateError('未预置路由: $key');
        },
      );
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      expect(client.sessionStore.current, isNull);

      final Result<AuthResult> login = await client.auth.login(
        const LoginRequest(username: 'alice_01', password: 'example-strong-password'),
      );
      expectSuccess(login, 'login');
      expect((login as ResultSuccess<AuthResult>).value.sessionToken, _token);
      expect(client.sessionStore.current?.sessionToken, _token);
      expect(client.sessionStore.current?.user.userId, '019a0000-0000-7000-8000-000000000001');
      expect(client.sessionStore.current?.isExpired, isFalse);

      final ApiHttpRequest loginRequest = transport.lastRequest;
      expect(loginRequest.method, 'POST');
      expect(loginRequest.uri.path, '/v1/auth/login');
      expect(loginRequest.headers.containsKey('Authorization'), isFalse);
      expect(loginRequest.headers['Content-Type'], 'application/json; charset=utf-8');
      expect(isUuidV7(loginRequest.headers['Idempotency-Key']!), isTrue);
      expect(decodeJsonBody(loginRequest), loadExampleJson('reqLogin'));

      final Result<User> me = await client.auth.me();
      expectSuccess(me, 'me');
      expect((me as ResultSuccess<User>).value.username, 'alice_01');
      final ApiHttpRequest meRequest = transport.lastRequest;
      expect(meRequest.headers['Authorization'], 'Bearer $_token');
      expect(meRequest.headers.containsKey('Idempotency-Key'), isFalse);
      expect(meRequest.bodyBytes, isNull);
      expect(transport.requests, hasLength(2));
    });

    test('显式幂等键原样发送；非法幂等键本地拦截', () async {
      final FakeTransport transport =
          FakeTransport(onSend: (_) => jsonResponse(loadExampleJson('auth')));
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      const String fixedKey = '019a0000-0000-7000-8000-0000000000f1';
      final Result<AuthResult> ok = await client.auth.login(
        const LoginRequest(username: 'alice_01', password: 'example-strong-password'),
        idempotencyKey: fixedKey,
      );
      expectSuccess(ok, 'login explicit key');
      expect(transport.lastRequest.headers['Idempotency-Key'], fixedKey);

      final Result<AuthResult> invalid = await client.auth.login(
        const LoginRequest(username: 'alice_01', password: 'example-strong-password'),
        idempotencyKey: 'not-a-uuid',
      );
      expectFailureCode(invalid, ContractErrorCodes.validationError);
      expect(transport.requests, hasLength(1));
    });

    test('required 端点缺少会话时本地返回 unauthorized 且不发送请求', () async {
      final FakeTransport transport = FakeTransport(onSend: (_) => jsonResponse(null));
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      final Result<User> me = await client.auth.me();
      expectFailureCode(me, ContractErrorCodes.unauthorized);
      final Result<void> logout = await client.auth.logout();
      expectFailureCode(logout, ContractErrorCodes.unauthorized);
      final Result<Server> update = await client.servers.update(
        _serverId,
        const UpdateServerRequest(name: 'New'),
      );
      expectFailureCode(update, ContractErrorCodes.unauthorized);
      expect(transport.requests, isEmpty);
    });

    test('bearer 覆盖（Enrollment / Host Token）使用显式凭据而非会话', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String key = _routeKey(request);
          if (key == 'POST /v1/auth/login') {
            return jsonResponse(loadExampleJson('auth'));
          }
          if (key == 'POST /v1/servers/register') {
            return jsonResponse(loadExampleJson('serverHostEnrollment'));
          }
          if (key == 'POST /v1/servers/{id}/heartbeat') {
            return jsonResponse(loadExampleJson('heartbeatResult'));
          }
          throw StateError('未预置路由: $key');
        },
      );
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      await client.auth.login(
        const LoginRequest(username: 'alice_01', password: 'example-strong-password'),
      );
      final Result<ServerHostEnrollmentResult> enrolled = await client.servers.enrollHost(
        const HostEnrollRequest(livekitUrl: 'wss://voice.example.com'),
        enrollmentToken: _enrollmentToken,
      );
      expectSuccess(enrolled, 'enrollHost');
      expect(transport.lastRequest.headers['Authorization'], 'Bearer $_enrollmentToken');
      expect(
        isUuidV7(transport.lastRequest.headers['Idempotency-Key']!),
        isTrue,
      );

      final Result<HeartbeatResult> heartbeat = await client.servers.heartbeat(
        _serverId,
        ServerHeartbeatRequest(
          livekitHealthy: true,
          serverTime: DateTime.utc(2026, 12, 25, 8, 5),
          onlineUsers: 3,
          activeRooms: 2,
        ),
        hostToken: _hostToken,
      );
      expectSuccess(heartbeat, 'heartbeat');
      expect(transport.lastRequest.headers['Authorization'], 'Bearer $_hostToken');
      expect(transport.lastRequest.headers.containsKey('Idempotency-Key'), isFalse);
      expect(
        decodeJsonBody(transport.lastRequest),
        <String, Object?>{
          'livekitHealthy': true,
          'serverTime': '2026-12-25T08:05:00Z',
          'onlineUsers': 3,
          'activeRooms': 2,
        },
      );

      final Result<HeartbeatResult> missing = await client.servers.heartbeat(
        _serverId,
        ServerHeartbeatRequest(livekitHealthy: true, serverTime: DateTime.utc(2026)),
        hostToken: '',
      );
      expectFailureCode(missing, ContractErrorCodes.unauthorized);
    });

    test('optional 端点无会话时不带 Authorization（访客）', () async {
      final FakeTransport transport =
          FakeTransport(onSend: (_) => jsonResponse(loadExampleJson('channel')));
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      final Result<Channel> guest = await client.channels.get(_channelId);
      expectSuccess(guest, 'channels.get guest');
      expect(transport.lastRequest.headers.containsKey('Authorization'), isFalse);

      await client.sessionStore.save(
        AuthSession(
          user: User.fromJson(loadExampleJson('user')),
          session: Session.fromJson(loadExampleJson('session')),
          sessionToken: _token,
        ),
      );
      final Result<Channel> member = await client.channels.get(_channelId);
      expectSuccess(member, 'channels.get member');
      expect(transport.lastRequest.headers['Authorization'], 'Bearer $_token');
    });
  });

  group('响应与错误处理', () {
    test('错误信封映射为 ApiFailure（含 details/requestId/statusCode）', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(
          loadExampleJson('error'),
          statusCode: 403,
          headers: const <String, String>{
            'x-request-id': '019a0000-0000-7000-8000-000000000001',
          },
        ),
      );
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      final Result<AuthResult> result = await client.auth.login(
        const LoginRequest(username: 'alice_01', password: 'example-strong-password'),
      );
      expectFailureCode(result, ContractErrorCodes.forbidden);
      final ApiFailure failure = (result as ResultFailure<AuthResult>).error as ApiFailure;
      expect(failure.statusCode, 403);
      expect(failure.message, 'server-scoped permission denied');
      expect(failure.details, <String, Object?>{'requiredRole': 'owner'});
      expect(failure.requestId, '019a0000-0000-7000-8000-000000000001');
      expect(failure.retryAfterSeconds, isNull);
      expect(client.sessionStore.current, isNull);
    });

    test('429 保留 Retry-After，onMeta 收到限流与幂等重放信息', () async {
      final List<ResponseMeta> metas = <ResponseMeta>[];
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(
          <String, Object?>{
            'error': <String, Object?>{
              'code': 'rate_limited',
              'message': 'slow down',
              'requestId': '019a0000-0000-7000-8000-0000000000aa',
            },
          },
          statusCode: 429,
          headers: const <String, String>{
            'retry-after': '30',
            'x-protocol-version': '1',
            'x-ratelimit-limit': '120',
            'x-ratelimit-remaining': '0',
            'x-ratelimit-reset': '1790000000',
            'idempotency-replayed': 'true',
          },
        ),
      );
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
        onMeta: metas.add,
      );
      final Result<AuthResult> result = await client.auth.login(
        const LoginRequest(username: 'alice_01', password: 'example-strong-password'),
      );
      expectFailureCode(result, ContractErrorCodes.rateLimited);
      final ApiFailure failure = (result as ResultFailure<AuthResult>).error as ApiFailure;
      expect(failure.retryAfterSeconds, 30);
      expect(failure.requestId, '019a0000-0000-7000-8000-0000000000aa');
      expect(metas, hasLength(1));
      expect(metas.single.rateLimitLimit, 120);
      expect(metas.single.rateLimitRemaining, 0);
      expect(metas.single.rateLimitReset, 1790000000);
      expect(metas.single.idempotencyReplayed, isTrue);
      expect(metas.single.protocolVersion, 1);
    });

    test('非 JSON / 字段缺失 / 传输异常映射为 invalid_response 或 network_error', () async {
      int calls = 0;
      final FakeTransport transport = FakeTransport(
        onSend: (_) {
          calls += 1;
          if (calls == 1) {
            return textResponse('<html>oops</html>', statusCode: 200);
          }
          if (calls == 2) {
            return jsonResponse(<String, Object?>{'unexpected': true});
          }
          if (calls == 3) {
            return ApiHttpResponse(
              statusCode: 200,
              headers: const <String, String>{},
              bodyBytes: Uint8List.fromList(<int>[0xff, 0xfe, 0xfd]),
            );
          }
          throw const ApiTransportException(ApiTransportErrorKind.timeout);
        },
      );
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      const LoginRequest request = LoginRequest(username: 'alice_01', password: 'example-strong-password');

      expectFailureCode(await client.auth.login(request), ContractErrorCodes.invalidResponse);
      expectFailureCode(await client.auth.login(request), ContractErrorCodes.invalidResponse);
      expectFailureCode(await client.auth.login(request), ContractErrorCodes.invalidResponse);

      final Result<AuthResult> timeout = await client.auth.login(request);
      expectFailureCode(timeout, ContractErrorCodes.networkError);
      expect((timeout as ResultFailure<AuthResult>).error.message, contains('超时'));
      expect(client.sessionStore.current, isNull);
    });
  });

  group('会话生命周期', () {
    late FakeTransport transport;
    late ControlPlaneClient client;

    setUp(() async {
      transport = FakeTransport(onSend: (_) => throw StateError('未配置'));
      client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      await client.sessionStore.save(
        AuthSession(
          user: User.fromJson(loadExampleJson('user')),
          session: Session.fromJson(loadExampleJson('session')),
          sessionToken: _token,
        ),
      );
    });

    test('logout 成功清除会话；网络失败保留；401 清除', () async {
      transport = FakeTransport(onSend: (_) => jsonResponse(null, statusCode: 204));
      client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      await client.sessionStore.save(
        AuthSession(
          user: User.fromJson(loadExampleJson('user')),
          session: Session.fromJson(loadExampleJson('session')),
          sessionToken: _token,
        ),
      );
      expectSuccess(await client.auth.logout(), 'logout');
      expect(transport.lastRequest.method, 'POST');
      expect(transport.lastRequest.uri.path, '/v1/auth/logout');
      expect(transport.lastRequest.headers['Authorization'], 'Bearer $_token');
      expect(transport.lastRequest.headers.containsKey('Idempotency-Key'), isFalse);
      expect(client.sessionStore.current, isNull);

      // 网络失败：保留本地会话以便重试。
      await client.sessionStore.save(
        AuthSession(
          user: User.fromJson(loadExampleJson('user')),
          session: Session.fromJson(loadExampleJson('session')),
          sessionToken: _token,
        ),
      );
      final FakeTransport offline = FakeTransport(
        onSend: (_) => throw const ApiTransportException(ApiTransportErrorKind.network),
      );
      final ControlPlaneClient offlineClient = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: offline,
        sessionStore: client.sessionStore,
      );
      expectFailureCode(await offlineClient.auth.logout(), ContractErrorCodes.networkError);
      expect(offlineClient.sessionStore.current, isNotNull);

      // 401：服务端已认定会话无效，本地清除。
      final FakeTransport unauthorized = FakeTransport(
        onSend: (_) => jsonResponse(
          <String, Object?>{
            'error': <String, Object?>{'code': 'unauthorized', 'message': 'revoked'},
          },
          statusCode: 401,
        ),
      );
      final ControlPlaneClient unauthorizedClient = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: unauthorized,
        sessionStore: client.sessionStore,
      );
      expectFailureCode(await unauthorizedClient.auth.logout(), ContractErrorCodes.unauthorized);
      expect(client.sessionStore.current, isNull);
    });

    test('refreshSession 用新令牌替换内存会话', () async {
      final Map<String, Object?> rotated = <String, Object?>{
        ...loadExampleJson('auth'),
        'sessionToken': 'opaque-session-token-rotated-0123456789',
      };
      final FakeTransport refreshTransport = FakeTransport(onSend: (_) => jsonResponse(rotated));
      final ControlPlaneClient refreshClient = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: refreshTransport,
        sessionStore: client.sessionStore,
      );
      expectSuccess(await refreshClient.auth.refreshSession(), 'refresh');
      expect(refreshTransport.lastRequest.headers['Authorization'], 'Bearer $_token');
      expect(isUuidV7(refreshTransport.lastRequest.headers['Idempotency-Key']!), isTrue);
      expect(refreshClient.sessionStore.current?.sessionToken, 'opaque-session-token-rotated-0123456789');
    });

    test('revokeSession 撤销当前会话会清除本地会话，撤销其他会话不会', () async {
      final FakeTransport revokeTransport = FakeTransport(onSend: (_) => jsonResponse(null, statusCode: 204));
      final ControlPlaneClient revokeClient = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: revokeTransport,
        sessionStore: client.sessionStore,
      );

      expectSuccess(await revokeClient.auth.revokeSession(_otherSessionId), 'revoke other');
      expect(revokeTransport.lastRequest.method, 'DELETE');
      expect(revokeTransport.lastRequest.uri.path, '/v1/auth/sessions/$_otherSessionId');
      expect(revokeClient.sessionStore.current, isNotNull);

      expectSuccess(await revokeClient.auth.revokeSession(_sessionId), 'revoke self');
      expect(revokeClient.sessionStore.current, isNull);
    });

    test('deleteAccount 成功后清除本地会话', () async {
      final FakeTransport deleteTransport = FakeTransport(onSend: (_) => jsonResponse(null, statusCode: 204));
      final ControlPlaneClient deleteClient = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: deleteTransport,
        sessionStore: client.sessionStore,
      );
      expectSuccess(await deleteClient.auth.deleteAccount(), 'deleteAccount');
      expect(deleteTransport.lastRequest.method, 'DELETE');
      expect(deleteTransport.lastRequest.uri.path, '/v1/account');
      expect(deleteClient.sessionStore.current, isNull);
    });

    test('oauth callback 需要关联确认时不保存会话', () async {
      final Map<String, Object?> needsLink = <String, Object?>{
        ...loadExampleJson('oauthCallback'),
        'requiresLinkConfirmation': true,
        'linkToken': 'link-token-example-0123456789abcdef',
      };
      final FakeTransport callbackTransport = FakeTransport(onSend: (_) => jsonResponse(needsLink));
      final InMemorySessionStore store = InMemorySessionStore();
      final ControlPlaneClient callbackClient = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: callbackTransport,
        sessionStore: store,
      );
      final Result<OAuthCallbackResult> result = await callbackClient.oauth.callback(
        OAuthProvider.github,
        const OAuthCallbackRequest(
          code: 'example-code',
          state: 'abcdef0123456789abcdef0123456789',
        ),
      );
      expectSuccess(result, 'oauth callback');
      expect((result as ResultSuccess<OAuthCallbackResult>).value.linkToken, isNotNull);
      expect(store.current, isNull);
    });
  });

  group('本地参数校验（不发送请求）', () {
    test('非法 ID、分页、角色、频道、消息、附件与资料返回 validation_error', () async {
      final FakeTransport transport = FakeTransport(onSend: (_) => jsonResponse(null));
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );

      expectFailureCode(await client.servers.get('not-a-uuid'), ContractErrorCodes.validationError);
      expectFailureCode(await client.servers.discover(limit: 0), ContractErrorCodes.validationError);
      expectFailureCode(await client.servers.discover(limit: 101), ContractErrorCodes.validationError);
      expectFailureCode(await client.servers.discover(cursor: 'abc'), ContractErrorCodes.validationError);
      expectFailureCode(
        await client.servers.setMemberRole(_serverId, _userId, ServerRole.unknown),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.servers.create(const CreateServerRequest(name: '')),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.servers.enrollHost(
          const HostEnrollRequest(livekitUrl: 'https://not-wss.example.com'),
          enrollmentToken: _enrollmentToken,
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.servers.heartbeat(
          _serverId,
          ServerHeartbeatRequest(livekitHealthy: true, serverTime: DateTime.utc(2026), onlineUsers: -1),
          hostToken: _hostToken,
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.channels.create(_serverId, const ChannelWriteRequest()),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.channels.create(
          _serverId,
          const ChannelWriteRequest(name: 'x', visibility: ChannelVisibility.unknown),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.channels.putWhitelist(
          _channelId,
          const Whitelist(channelId: _userId, userIds: <String>[]),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.liveKit.issueToken(_channelId, request: const IssueLiveKitTokenRequest(requestedTtlSeconds: 59)),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.liveKit.issueToken(_channelId, request: const IssueLiveKitTokenRequest(requestedTtlSeconds: 901)),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.chat.postMessage(_channelId, PostMessageRequest(content: 'x' * 501)),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.chat.postMessage(
          _channelId,
          const PostMessageRequest(content: 'hi', attachmentIds: <String>[_userId, _serverId]),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.attachments.authorizeUpload(
          _channelId,
          const UploadAuthorizationRequest(
            filename: 'a.bin',
            mimeType: 'application/octet-stream',
            sizeBytes: 5000000001,
            sha256Hex: _sha,
          ),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.attachments.authorizeUpload(
          _channelId,
          UploadAuthorizationRequest(
            filename: 'a.bin',
            mimeType: 'Not a mime',
            sizeBytes: 1,
            sha256Hex: _sha,
          ),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.attachments.authorizeUpload(
          _channelId,
          const UploadAuthorizationRequest(filename: 'a.bin', mimeType: 'text/plain', sizeBytes: 1, sha256Hex: 'zz'),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.oauth.start(
          OAuthProvider.unknown,
          const OAuthStartRequest(redirectUri: 'https://app.example.com/cb'),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.oauth.start(
          OAuthProvider.github,
          const OAuthStartRequest(redirectUri: 'http://app.example.com/cb'),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.livestreams.heartbeat(_livestreamId, request: const LivestreamHeartbeatRequest(viewerCount: -1)),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.profile.updateMine(const UpdateProfileRequest(expectedVersion: 0)),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.profile.updateMine(const UpdateProfileRequest(expectedVersion: 2), version: 3),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await client.profile.updateMine(
          const UpdateProfileRequest(expectedVersion: 2, avatarUrl: Present<String?>('http://insecure.example/a.png')),
        ),
        ContractErrorCodes.validationError,
      );
      expect(transport.requests, isEmpty);
    });

    test('分页响应与非法下一页字段', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(_emptyPage()),
      );
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      final Result<Page<ChatMessage>> empty = await client.chat.listMessages(_channelId);
      expectSuccess(empty, 'empty messages');
      expect((empty as ResultSuccess<Page<ChatMessage>>).value.items, isEmpty);
      expect(empty.value.nextCursor, isNull);
    });
  });

  group('全部 56 个控制平面端点', () {
    test('每个端点的方法、路径、鉴权与幂等要求符合契约', () async {
      final Map<String, ApiHttpResponse> routes = _cannedRoutes();
      expect(routes.length, 56);
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String key = _routeKey(request);
          final ApiHttpResponse? response = routes[key];
          if (response == null) {
            throw StateError('未预置路由: ${request.method} ${request.uri.path} ($key)');
          }
          return response;
        },
      );
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test/profile/'),
        transport: transport,
      );

      // ---- 账户与会话（9）----
      expectSuccess(
        await client.auth.register(const RegisterRequest(
          username: 'alice_01',
          displayName: 'Alice',
          password: 'example-strong-password',
        )),
        'register',
      );
      expectSuccess(
        await client.auth.login(const LoginRequest(username: 'alice_01', password: 'example-strong-password')),
        'login',
      );
      expectSuccess(await client.auth.me(), 'me');
      final Result<AuthResult> refreshed = await client.auth.refreshSession();
      expectSuccess(refreshed, 'refreshSession');
      expect((refreshed as ResultSuccess<AuthResult>).value.sessionToken, _token);
      expectSuccess(await client.auth.listSessions(limit: 20), 'listSessions');
      expectSuccess(await client.auth.revokeSession(_otherSessionId), 'revokeSession');
      expectSuccess(
        await client.auth.changePassword(const ChangePasswordRequest(
          currentPassword: 'example-strong-password',
          newPassword: 'another-strong-password',
        )),
        'changePassword',
      );
      expectSuccess(await client.auth.logout(), 'logout');
      expect(client.sessionStore.current, isNull);
      expectSuccess(
        await client.auth.login(const LoginRequest(username: 'alice_01', password: 'example-strong-password')),
        'login again',
      );
      expect(client.sessionStore.current, isNotNull);

      // ---- OAuth（5）----
      expectSuccess(
        await client.oauth.start(
          OAuthProvider.github,
          const OAuthStartRequest(redirectUri: 'https://app.example.com/oauth/callback'),
        ),
        'oauth start',
      );
      expectSuccess(
        await client.oauth.callback(
          OAuthProvider.google,
          const OAuthCallbackRequest(
            code: 'example-code',
            state: 'abcdef0123456789abcdef0123456789',
            codeVerifier: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          ),
        ),
        'oauth callback',
      );
      expectSuccess(await client.oauth.listIdentities(cursor: 'eyJ2Ijo', limit: 5), 'listIdentities');
      expectSuccess(
        await client.oauth.confirmLink(const OAuthLinkRequest(linkToken: 'link-token-example-0123456789abcdef')),
        'confirmLink',
      );
      expectSuccess(await client.oauth.unlink(OAuthProvider.steam), 'unlink');

      // ---- 服务器（15）----
      expectSuccess(await client.servers.discover(), 'discover servers');
      expectSuccess(
        await client.servers.create(const CreateServerRequest(name: 'Alice Server', region: 'ap-east')),
        'create server',
      );
      expectSuccess(
        await client.servers.enrollHost(
          const HostEnrollRequest(livekitUrl: 'wss://voice.example.com'),
          enrollmentToken: _enrollmentToken,
        ),
        'enrollHost',
      );
      expectSuccess(await client.servers.get(_serverId), 'get server');
      expectSuccess(
        await client.servers.update(
          _serverId,
          const UpdateServerRequest(
            name: 'Renamed',
            region: Present<String?>(null),
            limits: UpdateServerLimits(maxConcurrentUsers: 50, maxDownloadBytesPerUser: Present<int?>(null)),
          ),
        ),
        'update server',
      );
      expectSuccess(await client.servers.rotateHostToken(_serverId), 'rotateHostToken');
      expectSuccess(
        await client.servers.heartbeat(
          _serverId,
          ServerHeartbeatRequest(livekitHealthy: true, serverTime: DateTime.utc(2026, 12, 25, 8, 5)),
          hostToken: _hostToken,
        ),
        'server heartbeat',
      );
      expectSuccess(await client.servers.listMembers(_serverId, limit: 10), 'listMembers');
      expectSuccess(await client.servers.setMemberRole(_serverId, _userId, ServerRole.admin), 'setMemberRole');
      expectSuccess(await client.servers.kickMember(_serverId, _userId), 'kickMember');
      expectSuccess(
        await client.servers.createBan(
          _serverId,
          ModerationRequest(userId: _userId, reason: const Present<String?>('spam')),
        ),
        'createBan',
      );
      expectSuccess(await client.servers.revokeBan(_serverId, _userId), 'revokeBan');
      expectSuccess(await client.servers.createMute(_serverId, ModerationRequest(userId: _userId)), 'createMute');
      expectSuccess(await client.servers.revokeMute(_serverId, _userId), 'revokeMute');
      expectSuccess(await client.servers.delete(_serverId), 'delete server');

      // ---- 频道（9）----
      expectSuccess(await client.channels.list(_serverId, cursor: 'eyJ2Ijo'), 'list channels');
      expectSuccess(
        await client.channels.create(_serverId, const ChannelWriteRequest(name: 'general', topic: 'Voice')),
        'create channel',
      );
      expectSuccess(await client.channels.get(_channelId), 'get channel');
      expectSuccess(
        await client.channels.update(_channelId, const ChannelWriteRequest(topic: 'Updated')),
        'update channel',
      );
      expectSuccess(await client.channels.join(_channelId, request: const JoinChannelRequest()), 'join channel');
      expectSuccess(await client.channels.listMembers(_channelId), 'channel members');
      expectSuccess(await client.channels.getWhitelist(_channelId), 'get whitelist');
      expectSuccess(
        await client.channels.putWhitelist(
          _channelId,
          const Whitelist(channelId: _channelId, userIds: <String>[_userId]),
        ),
        'put whitelist',
      );
      expectSuccess(await client.channels.delete(_channelId), 'delete channel');

      // ---- LiveKit（1）----
      final Result<LiveKitTokenResult> token = await client.liveKit.issueToken(
        _channelId,
        request: const IssueLiveKitTokenRequest(requestedTtlSeconds: 300),
      );
      expectSuccess(token, 'issue livekit token');
      expect((token as ResultSuccess<LiveKitTokenResult>).value.token, isNotEmpty);

      // ---- 聊天（3）----
      expectSuccess(await client.chat.listMessages(_channelId, limit: 50), 'listMessages');
      expectSuccess(
        await client.chat.postMessage(_channelId, const PostMessageRequest(content: 'Hello from Windows!')),
        'postMessage',
      );
      expectSuccess(await client.chat.deleteMessage(_channelId, _messageId), 'deleteMessage');

      // ---- 附件控制平面（2）----
      expectSuccess(
        await client.attachments.authorizeUpload(
          _channelId,
          const UploadAuthorizationRequest(
            filename: 'notes.pdf',
            mimeType: 'application/pdf',
            sizeBytes: 5000000000,
            sha256Hex: _sha,
          ),
        ),
        'authorizeUpload',
      );
      expectSuccess(await client.attachments.getAttachment(_attachmentId), 'getAttachment');

      // ---- 直播（9）----
      expectSuccess(await client.livestreams.discover(), 'discover livestreams');
      expectSuccess(await client.livestreams.get(_livestreamId), 'get livestream');
      expectSuccess(
        await client.livestreams.request(
          _serverId,
          const CreateLivestreamRequestRequest(channelId: _channelId, title: 'Live Coding'),
        ),
        'request livestream',
      );
      expectSuccess(await client.livestreams.listRequests(_serverId), 'listLivestreamRequests');
      expectSuccess(
        await client.livestreams.decide(
          _serverId,
          _requestId,
          const LivestreamDecisionRequest(approved: true, title: 'Live Coding'),
        ),
        'decide livestream',
      );
      expectSuccess(
        await client.livestreams.heartbeat(_livestreamId, request: const LivestreamHeartbeatRequest(viewerCount: 5)),
        'livestream heartbeat',
      );
      expectSuccess(await client.livestreams.issueViewerToken(_livestreamId), 'viewer token');
      expectSuccess(
        await client.livestreams.report(
          _livestreamId,
          const ReportLivestreamRequest(reason: 'offensive content'),
        ),
        'report livestream',
      );
      expectSuccess(await client.livestreams.end(_livestreamId), 'end livestream');

      // ---- 资料（3）----
      expectSuccess(await client.profile.getMine(), 'getMyProfile');
      expectSuccess(
        await client.profile.updateMine(
          const UpdateProfileRequest(
            expectedVersion: 3,
            displayName: 'Alice',
            avatarUrl: Present<String?>(null),
            bio: 'Voice community owner',
          ),
        ),
        'updateMyProfile',
      );
      expectSuccess(await client.profile.get(_userId), 'getUserProfile');

      // ---- 删除账户（收尾，清除会话；第 9 个账户端点）----
      expectSuccess(await client.auth.deleteAccount(), 'deleteAccount');
      expect(client.sessionStore.current, isNull);

      // 全部预置路由均被调用到。
      final Set<String> usedRoutes = <String>{
        for (final ApiHttpRequest request in transport.requests) _routeKey(request),
      };
      expect(usedRoutes, routes.keys.toSet());
      expect(transport.requests, hasLength(57)); // 56 个端点，其中 login 调用 2 次

      final List<ApiHttpRequest> requests = transport.requests;
      for (final ApiHttpRequest request in requests) {
        final String key = _routeKey(request);
        expect(request.uri.scheme, 'https');
        expect(request.uri.host, 'api.example.test');
        expect(request.uri.path, startsWith('/profile/v1/'));
        expect(request.headers['X-Protocol-Version'], '1');
        expect(isUuidV7(request.headers['X-Request-Id']!), isTrue, reason: key);

        final String? authorization = request.headers['Authorization'];
        if (_publicRoutes.contains(key)) {
          expect(authorization, isNull, reason: key);
        } else if (key == 'POST /v1/servers/register') {
          expect(authorization, 'Bearer $_enrollmentToken', reason: key);
        } else if (key == 'POST /v1/servers/{id}/heartbeat') {
          expect(authorization, 'Bearer $_hostToken', reason: key);
        } else {
          expect(authorization, 'Bearer $_token', reason: key);
        }

        final String? idempotencyKey = request.headers['Idempotency-Key'];
        if (_idempotencyRequired.contains(key)) {
          expect(idempotencyKey, isNotNull, reason: key);
          expect(isUuidV7(idempotencyKey!), isTrue, reason: key);
        } else {
          expect(idempotencyKey, isNull, reason: key);
        }

        if (request.method == 'GET' || request.method == 'DELETE') {
          expect(request.bodyBytes, isNull, reason: key);
        }
        if (key == 'PATCH /v1/users/me/profile') {
          expect(request.headers['If-Match'], '3');
        } else {
          expect(request.headers.containsKey('If-Match'), isFalse, reason: key);
        }
      }
    });

    test('更新资料 If-Match 可由 version 参数指定，且与 expectedVersion 一致', () async {
      final FakeTransport transport =
          FakeTransport(onSend: (_) => jsonResponse(loadExampleJson('profile')));
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      await client.sessionStore.save(
        AuthSession(
          user: User.fromJson(loadExampleJson('user')),
          session: Session.fromJson(loadExampleJson('session')),
          sessionToken: _token,
        ),
      );
      final Result<UserProfile> result = await client.profile.updateMine(
        const UpdateProfileRequest(expectedVersion: 7, statusMessage: 'Away'),
        version: 7,
      );
      expectSuccess(result, 'update profile');
      expect(transport.lastRequest.headers['If-Match'], '7');
      expect(decodeJsonBody(transport.lastRequest), <String, Object?>{
        'expectedVersion': 7,
        'statusMessage': 'Away',
      });
    });
  });

  group('附件元数据与删除令牌响应头', () {
    Future<ControlPlaneClient> loggedInClient(FakeTransport transport) async {
      final ControlPlaneClient client = ControlPlaneClient(
        baseUrl: Uri.parse('https://api.example.test'),
        transport: transport,
      );
      await client.sessionStore.save(
        AuthSession(
          user: User.fromJson(loadExampleJson('user')),
          session: Session.fromJson(loadExampleJson('session')),
          sessionToken: _token,
        ),
      );
      return client;
    }

    test('getAttachmentAccess 读取 X-Attachment-Delete-Token，getAttachment 仍只返回元数据', () async {
      const String deleteToken = 'eyJ0eXAiOiJkZWxldGUifQ.c2lnbmF0dXJl';
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) => jsonResponse(
          loadExampleJson('attachment'),
          headers: const <String, String>{
            'X-Attachment-Delete-Token': deleteToken,
          },
        ),
      );
      final ControlPlaneClient client = await loggedInClient(transport);

      final Result<AttachmentAccess> access =
          await client.attachments.getAttachmentAccess(_attachmentId);
      expectSuccess(access, 'getAttachmentAccess');
      final AttachmentAccess value = (access as ResultSuccess<AttachmentAccess>).value;
      expect(value.attachment.attachmentId, _attachmentId);
      expect(value.deleteToken, deleteToken);
      expect(value.canDelete, isTrue);
      expect(transport.lastRequest.method, 'GET');
      expect(transport.lastRequest.uri.path, '/v1/attachments/$_attachmentId');

      // 旧接口保持一致：只返回契约内的 Attachment，不泄漏响应头令牌。
      final Result<Attachment> plain = await client.attachments.getAttachment(_attachmentId);
      expectSuccess(plain, 'getAttachment');
      expect((plain as ResultSuccess<Attachment>).value.attachmentId, _attachmentId);
    });

    test('普通成员（无删除令牌响应头）或畸形响应头时 deleteToken 为 null', () async {
      final List<Map<String, String>> headerCases = <Map<String, String>>[
        <String, String>{},
        <String, String>{'x-attachment-delete-token': ''},
        <String, String>{'x-attachment-delete-token': '   '},
        <String, String>{'x-attachment-delete-token': 'bad token with space'},
        <String, String>{'x-attachment-delete-token': 'bad\u0000token'},
        <String, String>{'x-attachment-delete-token': 'a' * 4097},
      ];
      for (final Map<String, String> headers in headerCases) {
        final FakeTransport transport = FakeTransport(
          onSend: (_) => jsonResponse(loadExampleJson('attachment'), headers: headers),
        );
        final ControlPlaneClient client = await loggedInClient(transport);
        final Result<AttachmentAccess> access =
            await client.attachments.getAttachmentAccess(_attachmentId);
        expectSuccess(access, 'getAttachmentAccess($headers)');
        final AttachmentAccess value = (access as ResultSuccess<AttachmentAccess>).value;
        expect(value.deleteToken, isNull, reason: '$headers 应按无删除权限处理');
        expect(value.canDelete, isFalse);
      }
    });

    test('parseAttachmentDeleteToken 头部名大小写不敏感并去除首尾空白', () {
      expect(
        parseAttachmentDeleteToken(
          const <String, String>{'X-ATTACHMENT-DELETE-TOKEN': '  abc.def  '},
        ),
        'abc.def',
      );
      expect(
        parseAttachmentDeleteToken(const <String, String>{'Authorization': 'Bearer x'}),
        isNull,
      );
      expect(
        parseAttachmentDeleteToken(<String, String>{
          'X-Attachment-Delete-Token': 'a' * 4096,
        }),
        isNotNull,
      );
      expect(
        parseAttachmentDeleteToken(<String, String>{
          'X-Attachment-Delete-Token': 'a' * 4097,
        }),
        isNull,
      );
      expect(
        parseAttachmentDeleteToken(
          const <String, String>{'X-Attachment-Delete-Token': 'a\tb'},
        ),
        isNull,
      );
    });

    test('失败响应不产生 AttachmentAccess（即使带删除令牌头）', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(
          <String, Object?>{
            'error': <String, Object?>{'code': 'not_found', 'message': '附件不存在'},
          },
          statusCode: 404,
          headers: const <String, String>{'X-Attachment-Delete-Token': 'should-be-ignored'},
        ),
      );
      final ControlPlaneClient client = await loggedInClient(transport);
      expectFailureCode(
        await client.attachments.getAttachmentAccess(_attachmentId),
        ContractErrorCodes.notFound,
      );
    });
  });
}
