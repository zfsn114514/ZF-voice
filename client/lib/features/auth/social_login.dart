/// 社交登录回环流程（spec 2.3.4 / FR-05 / AC-08）。
///
/// 流程：
/// 1. 在 127.0.0.1 临时端口（49152–65535）起本地回调接收器；
/// 2. 系统默认浏览器打开站点授权页，`return_to` 指向回环地址；
/// 3. 站点一次性 code 302 回环，接收器取 code 并交 [AuthApi.exchangeSocial]；
/// 4. 全程不出现手动粘贴回调地址的弹窗。
library;

import 'dart:async';
import 'dart:io';

import 'package:url_launcher/url_launcher.dart';

import 'auth_api.dart';
import 'auth_models.dart';

/// 支持的社交提供方（仅这三种，spec FR-05）。
enum SocialProvider {
  google('google'),
  github('github'),
  steam('steam');

  const SocialProvider(this.id);
  final String id;
}

class SocialLoginException implements Exception {
  SocialLoginException(this.message);
  final String message;
  @override
  String toString() => message;
}

class SocialLoginFlow {
  SocialLoginFlow();

  static const int _minPort = 49152;
  static const int _maxPort = 65535;
  static const Duration _callbackTimeout = Duration(minutes: 5);

  /// 拉起浏览器并等待回环 code，换回会话。
  Future<AuthSession> start({
    required SocialProvider provider,
    required String siteBaseUrl,
    required AuthApi api,
  }) async {
    final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    try {
      if (server.port < _minPort || server.port > _maxPort) {
        throw SocialLoginException('本地回调端口不在允许范围');
      }
      final String returnTo =
          'http://127.0.0.1:${server.port}/zfvoice/callback';
      final Uri startUri = Uri.parse(
        '$siteBaseUrl/api/voice/social/${provider.id}/start?return_to=${Uri.encodeComponent(returnTo)}',
      );

      final bool launched = await launchUrl(startUri, mode: LaunchMode.externalApplication);
      if (!launched) {
        throw SocialLoginException('无法打开系统浏览器');
      }

      final HttpRequest request = await _waitCallback(server).timeout(_callbackTimeout);
      final String? code = request.uri.queryParameters['code'];
      await _respondOk(request);
      if (code == null || code.isEmpty) {
        throw SocialLoginException('授权回调缺少 code');
      }
      return await api.exchangeSocial(code);
    } finally {
      await server.close(force: true);
    }
  }

  Future<HttpRequest> _waitCallback(HttpServer server) {
    final Completer<HttpRequest> completer = Completer<HttpRequest>();
    late final StreamSubscription<HttpRequest> sub;
    sub = server.listen((HttpRequest request) {
      if (request.uri.path == '/zfvoice/callback') {
        completer.complete(request);
        sub.cancel();
      } else {
        request.response.statusCode = HttpStatus.notFound;
        request.response.close();
      }
    });
    return completer.future;
  }

  Future<void> _respondOk(HttpRequest request) async {
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType.html;
    request.response.write(
      '<html><body style="font-family:sans-serif;text-align:center;padding:40px">'
      '<h3>授权完成，可以返回 ZFVoice</h3></body></html>',
    );
    await request.response.close();
  }

}
