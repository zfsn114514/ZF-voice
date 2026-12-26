/// 个人资料 API（站点契约 `PATCH /api/voice/me`）。
///
/// - 头像以 dataURL 上传（站点 `parseAvatar` 解码并魔数嗅探，≤2 MB）；
/// - 401 / 403 等失败统一映射为脱敏 [ApiFailure]，测试注入桩 HTTP 客户端。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../core/errors.dart';
import '../auth/auth_models.dart';

class ProfileApi {
  ProfileApi({
    http.Client? client,
    required this.siteBaseUrl,
    this.tokenProvider,
  }) : _client = client ?? http.Client();

  final http.Client _client;
  final String siteBaseUrl;
  final String? Function()? tokenProvider;

  static const Duration _timeout = Duration(seconds: 20);

  /// 更新昵称与/或头像；返回站点回传的用户信息。
  Future<AuthUser> updateMe({
    String? displayName,
    String? avatarDataUrl,
  }) async {
    final Map<String, Object?> body = <String, Object?>{
      if (displayName != null && displayName.trim().isNotEmpty)
        'displayName': displayName.trim(),
      if (avatarDataUrl != null && avatarDataUrl.isNotEmpty) 'avatar': avatarDataUrl,
    };
    if (body.isEmpty) {
      throw const ApiFailure(code: 'bad_request', message: '没有需要更新的内容');
    }

    final http.Response response;
    final String? token = tokenProvider?.call();
    try {
      response = await _client
          .patch(
            Uri.parse('$siteBaseUrl/api/voice/me'),
            headers: <String, String>{
              'Content-Type': 'application/json',
              if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
            },
            body: jsonEncode(body),
          )
          .timeout(_timeout);
    } on http.ClientException catch (err) {
      throw ApiFailure(code: 'network', message: '网络不可用，请检查连接后重试', cause: err);
    } on FormatException catch (err) {
      throw ApiFailure(code: 'protocol', message: '响应格式有误', cause: err);
    }

    if (response.statusCode == 401) {
      throw const ApiFailure(code: 'unauthorized', message: '登录已失效，请重新登录');
    }
    if (response.statusCode >= 400) {
      throw ApiFailure.fromHttpStatus(response.statusCode, cause: response);
    }

    final Object? decoded = _decode(response.body);
    final Object? userRaw = decoded is Map ? decoded['user'] ?? decoded : decoded;
    final Map<String, Object?> user = userRaw is Map<String, Object?>
        ? userRaw.cast<String, Object?>()
        : <String, Object?>{};
    return AuthUser.fromJson(user);
  }

  Object? _decode(String body) {
    try {
      return jsonDecode(body);
    } on FormatException {
      return null;
    }
  }

  void close() => _client.close();
}

/// 头像数据字节的便捷别名，保持控制器入参类型可读。
typedef AvatarSourceBytes = Uint8List;
