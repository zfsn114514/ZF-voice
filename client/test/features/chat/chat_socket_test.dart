/// 聊天 WebSocket 鉴权回退测试：票据握手失败时，改用 Bearer 互信 JWT 重试一次。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/chat/chat_socket.dart';

void main() {
  test('无票据且无 Bearer：握手失败直接抛出', () async {
    final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest request) {
      request.response.statusCode = HttpStatus.unauthorized;
      request.response.close();
    });
    try {
      final Uri uri = Uri.parse('ws://127.0.0.1:${server.port}/ws');
      await expectLater(
        IOChatTransport.connect(uri.toString()),
        throwsA(isA<Object>()),
      );
    } finally {
      await server.close();
    }
  });

  test('票据失败后带 Bearer 重试一次，连接成功', () async {
    int unauthenticated = 0;
    final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest request) async {
      final String? auth = request.headers.value('Authorization');
      if (auth == null || !auth.startsWith('Bearer ')) {
        unauthenticated += 1;
        request.response.statusCode = HttpStatus.unauthorized;
        await request.response.close();
        return;
      }
      await WebSocketTransformer.upgrade(request);
    });
    try {
      final Uri uri = Uri.parse('ws://127.0.0.1:${server.port}/ws');
      final IOChatTransport transport =
          await IOChatTransport.connect(uri.toString(), bearerToken: 'trust-jwt');
      expect(transport.done, isNotNull);
      transport.close();
      expect(unauthenticated, greaterThanOrEqualTo(1));
    } finally {
      await server.close();
    }
  });
}
