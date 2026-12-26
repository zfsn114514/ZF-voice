/// 站点进房 API（FR-07 / AC-11~14）：
///
/// - `POST /api/voice/room/:id/join`：取加入票据、LiveKit 地址与短期令牌；
/// - `POST /api/voice/rtc/livekit-token`：按自建服务器补发 LiveKit 令牌（备用）。
///
/// LiveKit 房间名必须等于 `channelId`，与网页端同房。HTTP 客户端可注入，测试打桩。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../core/errors.dart';
import '../control_plane/models.dart' show IceServer;

/// 进房结果。
@immutable
class JoinResult {
  const JoinResult({
    required this.channelId,
    required this.transport,
    this.url,
    this.token,
    this.serverId,
    this.iceServers = const <IceServer>[],
    this.notice,
    this.wsUrl,
  });

  /// LiveKit 房间名（与频道 ID 一致）。
  final String channelId;

  /// `livekit` | `cloudflare` | `mesh`（站点返回的传输方式）。
  final String transport;

  final String? url;
  final String? token;
  final String? serverId;
  final List<IceServer> iceServers;
  final String? notice;

  /// 房间聊天 WebSocket 完整地址（含 ticket）；为空表示站点未下发，不自己拼头。
  final String? wsUrl;

  /// 是否具备 LiveKit 连接所需的地址与令牌。
  bool get hasLivekit => url != null && url!.isNotEmpty && token != null && token!.isNotEmpty;

  /// 是否具备聊天信令连接所需地址。
  bool get hasChatSocket => wsUrl != null && wsUrl!.isNotEmpty;
}

class RoomApi {
  RoomApi({http.Client? client, required this.siteBaseUrl})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String siteBaseUrl;

  static const Duration _timeout = Duration(seconds: 15);

  /// POST /api/voice/channels/:id/join；[password] 为私有频道口令（可空）。
  Future<JoinResult> join({
    required String token,
    required String channelId,
    String? password,
  }) async {
    final Map<String, Object?> body = <String, Object?>{};
    if (password != null && password.isNotEmpty) body['password'] = password;
    final http.Response response = await _post(
      '$siteBaseUrl/api/voice/channels/$channelId/join',
      token: token,
      body: body,
    );
    _ensureOk(response);
    final Object? decoded = _tryDecode(response);
    if (decoded is! Map<String, Object?>) {
      throw const ApiFailure(code: 'protocol', message: '响应格式有误');
    }
    final Object? selfHosted = decoded['selfHosted'];
    String? url;
    String? lkToken;
    String? serverId;
    if (selfHosted is Map<String, Object?>) {
      url = selfHosted['url']?.toString();
      lkToken = selfHosted['token']?.toString();
    }
    final Object? channelRaw = decoded['channel'];
    if (channelRaw is Map<String, Object?>) {
      serverId = channelRaw['serverId']?.toString();
    }
    final List<IceServer> ice = <IceServer>[];
    final Object? iceRaw = decoded['iceServers'];
    if (iceRaw is List) {
      for (final Object? item in iceRaw) {
        if (item is Map) ice.add(IceServer.fromJson(item));
      }
    }
    final String transport = decoded['transport']?.toString() ?? 'mesh';
    final String? wsUrl = _resolveWsUrl(decoded['wsUrl']?.toString(), decoded['ticket']?.toString(), channelId);
    return JoinResult(
      channelId: channelId,
      transport: transport,
      url: url,
      token: lkToken,
      serverId: serverId,
      iceServers: ice,
      notice: decoded['notice']?.toString(),
      wsUrl: wsUrl,
    );
  }

  String? _resolveWsUrl(String? wsUrl, String? ticket, String channelId) {
    if (wsUrl != null && wsUrl.isNotEmpty) return wsUrl;
    if (ticket == null || ticket.isEmpty) return null;
    final Uri? base = Uri.tryParse(siteBaseUrl);
    if (base == null || base.host.isEmpty) return null;
    final String scheme = base.scheme == 'https' ? 'wss' : 'ws';
    return Uri(
      scheme: scheme,
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: '/api/voice/room/$channelId/ws',
      queryParameters: <String, String>{'ticket': ticket},
    ).toString();
  }

  /// POST /api/voice/rtc/livekit-token：备用 LiveKit 令牌补发。
  Future<JoinResult> issueLivekitToken({
    required String token,
    required String serverId,
    required String channelId,
  }) async {
    final http.Response response = await _post(
      '$siteBaseUrl/api/voice/rtc/livekit-token',
      token: token,
      body: <String, Object?>{'serverId': serverId, 'channelId': channelId},
    );
    _ensureOk(response);
    final Object? decoded = _tryDecode(response);
    if (decoded is! Map<String, Object?>) {
      throw const ApiFailure(code: 'protocol', message: '响应格式有误');
    }
    return JoinResult(
      channelId: channelId,
      transport: 'livekit',
      url: decoded['url']?.toString(),
      token: decoded['token']?.toString(),
      serverId: serverId,
    );
  }

  Future<http.Response> _post(
    String url, {
    required String token,
    required Map<String, Object?> body,
  }) async {
    try {
      return await _client
          .post(
            Uri.parse(url),
            headers: <String, String>{
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
              'X-Protocol-Version': '1',
            },
            body: jsonEncode(body),
          )
          .timeout(_timeout);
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
