/// 站点频道 API（spec 2.8 / FR-06 / AC-10）：匿名可读公开频道，可选 Bearer。
///
/// - 列表：`GET /api/voice/channels`；
/// - 创建 / 重命名 / 删除：Bearer；游客由服务端 403 拒绝；
/// - 自建后端连通性：`POST /api/voice/servers/test`，中文 message 原样返回。
///
/// HTTP 客户端可注入（`package:http`），单元测试用桩客户端打桩，不访问真实网络。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../core/errors.dart';
import 'channel_models.dart';

/// 站点自建后端连通性探测结果。
@immutable
class ServerTestResult {
  const ServerTestResult({
    required this.reachable,
    required this.message,
    this.latencyMs,
  });

  final bool reachable;
  final String message;
  final int? latencyMs;

  factory ServerTestResult.fromJson(Map<String, Object?> json) =>
      ServerTestResult(
        reachable: json['reachable'] == true,
        message: json['message']?.toString() ?? '',
        latencyMs: json['latencyMs'] is int ? json['latencyMs'] as int : null,
      );
}

class ChannelsApi {
  ChannelsApi({http.Client? client, required this.siteBaseUrl})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String siteBaseUrl;

  static const Duration _timeout = Duration(seconds: 15);

  /// GET /api/voice/channels；[token] 为空时匿名读取公开频道。
  Future<List<ChannelSummary>> fetchChannels({String? token}) async {
    final http.Response response = await _get(
      Uri.parse('$siteBaseUrl/api/voice/channels'),
      token: token,
    );
    _ensureOk(response);
    final Object? decoded = _tryDecode(response);
    if (decoded is! Map<String, Object?>) return const <ChannelSummary>[];
    // 站点返回 `{ items }`；兼容旧 `{ channels }` 与裸列表。
    final Object? list = decoded['items'] ?? decoded['channels'];
    if (list is! List) return const <ChannelSummary>[];
    return list
        .whereType<Map<Object?, Object?>>()
        .map((Object? e) => ChannelSummary.fromJson(Map<String, Object?>.from(e as Map)))
        .toList();
  }

  /// POST /api/voice/channels。
  Future<ChannelSummary> createChannel({
    required String? token,
    required String name,
    String descr = '',
    String visibility = 'public',
    String? password,
    String backend = 'cloudflare',
    String? host,
    int? port,
    bool tls = true,
    int? maxUsers,
  }) async {
    final Map<String, Object?> body = <String, Object?>{
      'name': name,
      'descr': descr,
      'visibility': visibility,
      'backend': backend,
      'maxUsers': maxUsers ?? 20,
    };
    if (password != null && password.isNotEmpty) body['password'] = password;
    if (backend == 'self_hosted') {
      if (host != null) body['host'] = host;
      if (port != null) body['port'] = port;
      body['tls'] = tls;
    }
    final http.Response response = await _postJson(
      Uri.parse('$siteBaseUrl/api/voice/channels'),
      token: token,
      body: body,
    );
    return _channelFromResponse(response);
  }

  /// PATCH /api/voice/channels/:id。
  Future<ChannelSummary> updateChannel({
    required String? token,
    required String id,
    String? name,
    String? descr,
    String? visibility,
    String? password,
    int? maxUsers,
  }) async {
    final Map<String, Object?> body = <String, Object?>{};
    if (name != null) body['name'] = name;
    if (descr != null) body['descr'] = descr;
    if (visibility != null) body['visibility'] = visibility;
    if (password != null) body['password'] = password;
    if (maxUsers != null) body['maxUsers'] = maxUsers;
    final http.Response response = await _patchJson(
      Uri.parse('$siteBaseUrl/api/voice/channels/$id'),
      token: token,
      body: body,
    );
    return _channelFromResponse(response);
  }

  /// DELETE /api/voice/channels/:id；房内有人时服务端返回 409 文案。
  Future<void> deleteChannel({required String? token, required String id}) async {
    final http.Response response = await _send(
      method: 'DELETE',
      uri: Uri.parse('$siteBaseUrl/api/voice/channels/$id'),
      token: token,
    );
    _ensureOk(response);
  }

  /// POST /api/voice/servers/test；返回服务端中文探测文案，原样呈现。
  Future<ServerTestResult> testServer({
    required String? token,
    required String host,
    int? port,
    bool tls = true,
  }) async {
    final http.Response response = await _postJson(
      Uri.parse('$siteBaseUrl/api/voice/servers/test'),
      token: token,
      body: <String, Object?>{
        'host': host,
        if (port != null) 'port': port,
        'tls': tls,
      },
    );
    _ensureOk(response);
    final Object? decoded = _tryDecode(response);
    if (decoded is! Map<String, Object?>) {
      return const ServerTestResult(
        reachable: false,
        message: '响应格式有误',
      );
    }
    return ServerTestResult.fromJson(decoded);
  }

  Future<http.Response> _get(Uri uri, {String? token}) async {
    return _send(method: 'GET', uri: uri, token: token);
  }

  Future<http.Response> _postJson(
    Uri uri, {
    required String? token,
    required Map<String, Object?> body,
  }) async {
    return _send(
      method: 'POST',
      uri: uri,
      token: token,
      body: jsonEncode(body),
    );
  }

  Future<http.Response> _patchJson(
    Uri uri, {
    required String? token,
    required Map<String, Object?> body,
  }) async {
    return _send(
      method: 'PATCH',
      uri: uri,
      token: token,
      body: jsonEncode(body),
    );
  }

  Future<http.Response> _send({
    required String method,
    required Uri uri,
    String? token,
    String? body,
  }) async {
    final Map<String, String> headers = <String, String>{
      'Content-Type': 'application/json',
      'X-Protocol-Version': '1',
      if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
    };
    try {
      final http.Response response = await _client
          .send(http.Request(method, uri)..headers.addAll(headers)..body = body ?? '')
          .timeout(_timeout)
          .then(http.Response.fromStream);
      return response;
    } on http.ClientException catch (err) {
      throw ApiFailure(
        code: 'network',
        message: '网络不可用，请检查连接后重试',
        cause: err,
      );
    } on FormatException catch (err) {
      throw ApiFailure(code: 'protocol', message: '响应格式有误', cause: err);
    }
  }

  ChannelSummary _channelFromResponse(http.Response response) {
    _ensureOk(response);
    final Object? decoded = _tryDecode(response);
    if (decoded is Map<String, Object?> && decoded['channel'] is Map) {
      return ChannelSummary.fromJson(Map<String, Object?>.from(decoded['channel'] as Map));
    }
    if (decoded is Map<String, Object?>) {
      return ChannelSummary.fromJson(decoded);
    }
    throw const ApiFailure(code: 'protocol', message: '响应格式有误');
  }

  void _ensureOk(http.Response response) {
    if (response.statusCode == 401) {
      throw const ApiFailure(code: 'unauthorized', message: '登录已失效，请重新登录');
    }
    if (response.statusCode >= 400) {
      throw ApiFailure.fromHttpStatus(
        response.statusCode,
        message: _extractError(response),
        cause: response,
      );
    }
  }

  /// 优先取站点 `error` 字段（中文原文），其次状态码兜底文案。
  String? _extractError(http.Response response) {
    final Object? decoded = _tryDecode(response);
    if (decoded is Map<String, Object?>) {
      final Object? error = decoded['error'] ?? decoded['message'];
      if (error is String && error.isNotEmpty) return error;
    }
    return null;
  }

  Object? _tryDecode(http.Response response) {
    try {
      return jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
    } on FormatException {
      return null;
    }
  }

  void close() => _client.close();
}
