/// 本机回环 LiveKit 令牌签发客户端。
///
/// 与 ZFSNwebsite/tools/livekit/local-token-server.mjs 配套（默认 127.0.0.1:7882）。
/// 登录后客户端凭站点签发的 localSession 换取 LiveKit 令牌，加入频道不经过 Cloudflare；
/// 本机服务未启动、版本过旧或移动端时返回 null，由 RoomController 回退站点 /join。
/// 严禁向本机服务发送明文身份字段：身份只从签名凭证中解析。
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'room_api.dart';

class LocalRoomApi {
  LocalRoomApi({http.Client? client, this.baseUrl = kDefaultBaseUrl})
    : _client = client ?? http.Client();

  static const String kDefaultBaseUrl = 'http://127.0.0.1:7882';
  static const Duration _probeTimeout = Duration(milliseconds: 350);

  final http.Client _client;
  final String baseUrl;

  /// 探测本机服务健康状态；旧版服务（/health 泄露 apiKey）视为需升级，返回 null。
  Future<Map<String, Object?>?> _probeHealth() async {
    try {
      final http.Response response = await _client
          .get(Uri.parse('$baseUrl/health'))
          .timeout(_probeTimeout);
      if (response.statusCode != 200) return null;
      final Object? decoded = jsonDecode(response.body);
      if (decoded is! Map<String, Object?>) return null;
      if (decoded['ok'] != true) return null;
      if (decoded.containsKey('apiKey')) return null;
      if (decoded['version'] == null) return null;
      return decoded;
    } catch (_) {
      return null;
    }
  }

  /// 本机签发服务是否可用（短超时，不影响进房速度）。
  Future<bool> isAvailable() async => await _probeHealth() != null;

  /// 用站点签发的本机会话凭证换取本机 LiveKit 凭据；不可用时返回 null。
  Future<JoinResult?> issueToken({
    required String channelId,
    required String localSession,
  }) async {
    if (!(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return null;
    }
    if (localSession.isEmpty || channelId.isEmpty) return null;
    if (await _probeHealth() == null) return null;
    try {
      final http.Response response = await _client
          .post(
            Uri.parse('$baseUrl/token'),
            headers: <String, String>{'Content-Type': 'application/json'},
            body: jsonEncode(<String, Object?>{
              'channelId': channelId,
              'localSession': localSession,
            }),
          )
          .timeout(const Duration(seconds: 2));
      if (response.statusCode != 200) return null;
      final Object? decoded = jsonDecode(response.body);
      if (decoded is! Map<String, Object?>) return null;
      final String? url = decoded['url']?.toString();
      final String? token = decoded['token']?.toString();
      if (url == null || url.isEmpty || token == null || token.isEmpty) {
        return null;
      }
      return JoinResult(
        channelId: channelId,
        transport: 'livekit',
        url: url,
        token: token,
      );
    } catch (_) {
      return null;
    }
  }
}
