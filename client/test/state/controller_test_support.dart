/// 控制器与界面测试的共享装配：FakeTransport 驱动的真实 `ControlPlaneClient`。
library;

import 'dart:async';

import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';

import '../features/control_plane/test_support.dart';

export '../features/control_plane/test_support.dart'
    show
        FakeTransport,
        SendHandler,
        OpenHandler,
        decodeJsonBody,
        jsonResponse,
        loadExampleJson,
        normalizePath,
        streamResponse,
        textResponse;

/// 契约示例中的测试用会话令牌（仅存在于测试夹具，不进入任何界面）。
const String kExampleSessionToken = 'opaque-session-token-example-0123456789abcdef';

/// 构造指向假主机的客户端。
ControlPlaneClient buildTestClient({
  required SendHandler onSend,
  OpenHandler? onOpen,
  SessionStore? sessionStore,
}) {
  return ControlPlaneClient(
    baseUrl: Uri.parse('https://cp.example.test'),
    transport: FakeTransport(onSend: onSend, onOpen: onOpen),
    sessionStore: sessionStore ?? InMemorySessionStore(),
  );
}

/// 构造契约错误信封响应。
ApiHttpResponse errorResponse(
  String code,
  String message, {
  int statusCode = 400,
  String? requestId,
  Map<String, String> headers = const <String, String>{},
}) {
  return jsonResponse(
    <String, Object?>{
      'error': <String, Object?>{
        'code': code,
        'message': message,
        if (requestId != null) 'requestId': requestId,
      },
    },
    statusCode: statusCode,
    headers: headers,
  );
}

/// 用契约示例登录响应预置会话。
Future<AuthSession> seedSession(SessionStore store) async {
  final AuthResult auth = AuthResult.fromJson(loadExampleJson('auth'));
  final AuthSession session = AuthSession.fromAuthResult(auth);
  await store.save(session);
  return session;
}

/// 便捷：已登录会话控制器。
Future<AppSessionController> loggedInController({
  required SendHandler onSend,
  OpenHandler? onOpen,
}) async {
  final InMemorySessionStore store = InMemorySessionStore();
  await seedSession(store);
  return AppSessionController(
    client: buildTestClient(onSend: onSend, onOpen: onOpen, sessionStore: store),
  );
}

/// 构造分页响应体。
Map<String, Object?> pageBody(
  List<Object?> items, {
  String? nextCursor,
  bool hasMore = false,
}) {
  return <String, Object?>{
    'items': items,
    'nextCursor': nextCursor,
    'hasMore': hasMore,
  };
}
