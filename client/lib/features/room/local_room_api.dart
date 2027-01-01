/// 本机回环 LiveKit 令牌签发客户端。
///
/// 与 ZFSNwebsite/tools/livekit/local-token-server.mjs 配套（默认 127.0.0.1:7882）。
/// 登录后客户端凭已认证身份直接向本机换取 LiveKit 令牌，加入频道不经过 Cloudflare；
/// 本机服务未启动或移动端时返回 null，由 RoomController 回退站点 /join。
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../auth/auth_models.dart';
import 'room_api.dart';

class LocalRoomApi {
  LocalRoomApi({http.Client? client, this.baseUrl = kDefaultBaseUrl})
    : _client = client ?? http.Client();

  static const String kDefaultBaseUrl = 'http://127.0.0.1:7882';
  static const Duration _probeTimeout = Duration(milliseconds: 350);

  final http.Client _client;
  final String baseUrl;

  /// 本机签发服务是否可用（短超时，不影响进房速度）。
  Future<bool> isAvailable() async {
    try {
      final http.Response response = await _client
          .get(Uri.parse('$baseUrl/health'))
          .timeout(_probeTimeout);
      if (response.statusCode != 200) return false;
      final Object? decoded = jsonDecode(response.body);
      return decoded is Map && decoded['ok'] == true;
    } catch (_) {
      return false;
    }
  }

  /// 用当前登录身份换取本机 LiveKit 凭据；不可用时返回 null。
  Future<JoinResult?> issueToken({
    required String channelId,
    required AuthUser user,
  }) async {
    if (!(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return null;
    }
    if (user.id.isEmpty || channelId.isEmpty) return null;
    if (!await isAvailable()) return null;
    try {
      final http.Response response = await _client
          .post(
            Uri.parse('$baseUrl/token'),
            headers: <String, String>{'Content-Type': 'application/json'},
            body: jsonEncode(<String, Object?>{
              'channelId': channelId,
              'userId': user.id,
              'displayName': user.displayName,
              'role': user.role.name,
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
