/// 认证 API 客户端（spec 2.3 / 2.8）。
///
/// - 登录 / 注册 / 游客 / 社交交换走镜像控制平面签发客户端令牌；
/// - HTTP 客户端可注入（`package:http`），单元测试用桩客户端打桩，不访问真实网络；
/// - 401 统一抛 [AuthUnauthorized]，由控制器清会话；错误一律脱敏。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../core/errors.dart';
import '../control_plane/uuid_v7.dart';
import 'auth_models.dart';

/// 401 / 令牌失效：控制器据此清会话并回到内部登录态（不丢本地缓存）。
class AuthUnauthorized extends ApiFailure {
  const AuthUnauthorized({super.cause})
      : super(code: 'unauthorized', message: '登录已失效，请重新登录');
}

class AuthApi {
  AuthApi({
    http.Client? client,
    required this.controlPlaneBaseUrl,
    required this.siteBaseUrl,
  }) : _client = client ?? http.Client();

  final http.Client _client;

  /// 镜像控制平面基址（签发客户端令牌）。
  final String controlPlaneBaseUrl;

  /// 站点基址（/api/voice/*）。
  final String siteBaseUrl;

  static const Duration _timeout = Duration(seconds: 15);

  /// 账号密码登录（镜像，无验证码 / 邀请码）。
  Future<AuthSession> login(String username, String password) => _postAuth(
        '$controlPlaneBaseUrl/v1/auth/login',
        <String, Object?>{'username': username, 'password': password},
      );

  /// 注册（镜像端点忽略站点 registrationOpen 开关，客户端永远可注册）。
  Future<AuthSession> register({
    required String username,
    required String displayName,
    required String password,
  }) =>
      _postAuth(
        '$controlPlaneBaseUrl/v1/auth/register',
        <String, Object?>{
          'username': username,
          'displayName': displayName,
          'password': password,
        },
      );

  /// 游客：镜像创建 role=guest 账号，无需填写信息。
  Future<AuthSession> guest() => _postAuth(
        '$controlPlaneBaseUrl/v1/auth/guest',
        const <String, Object?>{},
      );

  /// 社交登录一次性 code 换令牌（站点端点）。
  Future<AuthSession> exchangeSocial(String code) => _postAuth(
        '$siteBaseUrl/api/voice/social/exchange',
        <String, Object?>{'code': code},
      );

  Future<AuthSession> _postAuth(String url, Map<String, Object?> body) async {
    final http.Response response;
    try {
      response = await _client
          .post(Uri.parse(url),
              headers: <String, String>{
                'Content-Type': 'application/json',
                'X-Protocol-Version': '1',
                // 镜像登录 / 注册端点要求 UUIDv7 幂等键（契约 §1.8）。
                'Idempotency-Key': generateUuidV7(),
              },
              body: jsonEncode(body))
          .timeout(_timeout);
    } on http.ClientException catch (err) {
      throw ApiFailure(code: 'network', message: '网络不可用，请检查连接后重试', cause: err);
    } on FormatException catch (err) {
      throw ApiFailure(code: 'protocol', message: '响应格式有误', cause: err);
    }

    if (response.statusCode == 401) throw AuthUnauthorized(cause: response);
    if (response.statusCode >= 400) {
      throw _mapFailure(response);
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
    } on FormatException {
      throw const ApiFailure(code: 'protocol', message: '响应格式有误');
    }
    if (decoded is! Map<String, Object?>) {
      throw const ApiFailure(code: 'protocol', message: '响应格式有误');
    }
    return _sessionFromJson(decoded);
  }

  AuthSession _sessionFromJson(Map<String, Object?> json) {
    final String? token = json['token']?.toString() ??
        json['sessionToken']?.toString() ??
        json['accessToken']?.toString();
    if (token == null || token.isEmpty) {
      throw const ApiFailure(code: 'protocol', message: '响应缺少令牌');
    }
    final Object? userRaw = json['user'] is Map ? json['user'] : json;
    final Map<String, Object?> user =
        userRaw is Map<String, Object?> ? userRaw : <String, Object?>{};
    final String? expiresRaw = json['expiresAt']?.toString() ??
        json['expires_at']?.toString();
    final String? localRaw = json['localSession']?.toString();
    return AuthSession(
      token: token,
      user: AuthUser.fromJson(user),
      expiresAt: expiresRaw == null ? null : DateTime.tryParse(expiresRaw),
      localSession: (localRaw == null || localRaw.isEmpty) ? null : localRaw,
    );
  }

  /// 从站点 /api/voice/me 拉取本机会话凭证（仅内存使用）。
  /// 失败返回 null，不影响登录主流程；401 会由站点 API 调用链另行处理。
  Future<String?> fetchLocalSession(String bearerToken) async {
    if (bearerToken.isEmpty) return null;
    try {
      final http.Response response = await _client
          .get(
            Uri.parse('$siteBaseUrl/api/voice/me'),
            headers: <String, String>{
              'Authorization': 'Bearer $bearerToken',
              'X-Protocol-Version': '1',
            },
          )
          .timeout(_timeout);
      if (response.statusCode != 200) return null;
      final Object? decoded =
          jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
      if (decoded is! Map<String, Object?>) return null;
      final String? local = decoded['localSession']?.toString();
      return (local == null || local.isEmpty) ? null : local;
    } on Object {
      return null;
    }
  }

  ApiFailure _mapFailure(http.Response response) {
    final ApiFailure? parsed = ApiFailure.tryFromJson(_tryDecode(response.body));
    if (parsed != null) return parsed;
    return ApiFailure.fromHttpStatus(response.statusCode, cause: response);
  }

  Map<String, Object?>? _tryDecode(String body) {
    try {
      final Object? decoded = jsonDecode(body);
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  void close() => _client.close();
}
