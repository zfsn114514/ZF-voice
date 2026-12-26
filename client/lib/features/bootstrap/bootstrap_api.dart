/// 站点引导 API（spec 2.8 / M2）：GET /api/voice/bootstrap，一次拉取
/// user / channels / settings / capabilities；可选 Bearer，匿名可读公开频道。
///
/// - HTTP 客户端可注入（`package:http`），单元测试用桩客户端打桩，不访问真实网络；
/// - 401 统一抛 [BootstrapUnauthorized]，由控制器联动认证层清会话；错误一律脱敏。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../core/errors.dart';
import '../auth/auth_models.dart';
import '../channels/channel_models.dart';

/// 401 / 令牌失效：联动认证层清会话并回到内部登录态（不丢本地缓存）。
class BootstrapUnauthorized extends ApiFailure {
  const BootstrapUnauthorized({super.cause})
      : super(code: 'unauthorized', message: '登录已失效，请重新登录');
}

/// 引导结果；[user] 匿名时为 null，[channels] 为当前可见频道列表。
@immutable
class BootstrapResult {
  const BootstrapResult({
    this.user,
    required this.channels,
    this.settings = const <String, Object?>{},
    this.capabilities = const <String, Object?>{},
    required this.fetchedAt,
  });

  final AuthUser? user;
  final List<ChannelSummary> channels;
  final Map<String, Object?> settings;
  final Map<String, Object?> capabilities;
  final DateTime fetchedAt;
}

class BootstrapApi {
  BootstrapApi({http.Client? client, required this.siteBaseUrl})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String siteBaseUrl;

  static const Duration _timeout = Duration(seconds: 15);

  /// GET /api/voice/bootstrap；[token] 为空时匿名读取公开频道。
  Future<BootstrapResult> fetch({String? token}) async {
    final http.Response response;
    try {
      response = await _client
          .get(
            Uri.parse('$siteBaseUrl/api/voice/bootstrap'),
            headers: <String, String>{
              if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
              'X-Protocol-Version': '1',
            },
          )
          .timeout(_timeout);
    } on http.ClientException catch (err) {
      throw ApiFailure(code: 'network', message: '网络不可用，请检查连接后重试', cause: err);
    } on FormatException catch (err) {
      throw ApiFailure(code: 'protocol', message: '响应格式有误', cause: err);
    }

    if (response.statusCode == 401) throw BootstrapUnauthorized(cause: response);
    if (response.statusCode >= 400) {
      throw ApiFailure.fromHttpStatus(response.statusCode, cause: response);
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

    final Object? userRaw = decoded['user'];
    final AuthUser? user = userRaw is Map<String, Object?>
        ? AuthUser.fromJson(Map<String, Object?>.from(userRaw))
        : null;

    final Object? list = decoded['channels'];
    final List<ChannelSummary> channels = list is List
        ? list
            .whereType<Map<Object?, Object?>>()
            .map((Object? e) => ChannelSummary.fromJson(Map<String, Object?>.from(e as Map)))
            .toList()
        : const <ChannelSummary>[];

    final Object? settingsRaw = decoded['settings'];
    final Map<String, Object?> settings = settingsRaw is Map<String, Object?>
        ? Map<String, Object?>.from(settingsRaw)
        : const <String, Object?>{};

    final Object? capsRaw = decoded['capabilities'];
    final Map<String, Object?> capabilities = capsRaw is Map<String, Object?>
        ? Map<String, Object?>.from(capsRaw)
        : const <String, Object?>{};

    return BootstrapResult(
      user: user,
      channels: channels,
      settings: settings,
      capabilities: capabilities,
      fetchedAt: DateTime.now().toUtc(),
    );
  }

  void close() => _client.close();
}
