/// 直播 API（站点实测契约，spec 2.9 / FR-10）。
///
/// - 列表匿名可读；开播登记 → 201 `{liveId, room}`；
/// - 主播可发布令牌复用 `/api/voice/rtc/livekit-token`，`channelId` 即 LiveKit 房间名；
/// - 观看令牌 `canPublish=false / canSubscribe=true`；
/// - 观众软上限 20 由客户端按 `viewerSoftCap` 做软提示。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../core/errors.dart';

class LiveStreamSummary {
  const LiveStreamSummary({
    required this.id,
    required this.title,
    this.ownerName,
    this.viewerCount = 0,
    this.viewerSoftCap = 20,
    this.room,
  });

  final String id;
  final String title;
  final String? ownerName;
  final int viewerCount;
  final int viewerSoftCap;
  final String? room;

  factory LiveStreamSummary.fromJson(Map<String, Object?> json) => LiveStreamSummary(
        id: json['id']?.toString() ?? json['liveId']?.toString() ?? '',
        title: json['title']?.toString() ?? '',
        ownerName: json['ownerName']?.toString() ?? json['owner']?.toString(),
        viewerCount: json['viewerCount'] is int ? json['viewerCount'] as int : 0,
        viewerSoftCap: json['viewerSoftCap'] is int ? json['viewerSoftCap'] as int : 20,
        room: json['room']?.toString(),
      );
}

class LiveCredentials {
  const LiveCredentials({
    required this.token,
    required this.room,
    this.livekitUrl,
    this.subscriber = false,
  });

  final String token;
  final String room;
  final String? livekitUrl;
  final bool subscriber;

  factory LiveCredentials.fromJson(Map<String, Object?> json) => LiveCredentials(
        token: json['token']?.toString() ?? '',
        room: json['room']?.toString() ?? '',
        livekitUrl: json['livekitUrl']?.toString(),
        subscriber: json['subscriber'] == true,
      );
}

class LiveApi {
  LiveApi({http.Client? client, required this.siteBaseUrl, this.tokenProvider})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String siteBaseUrl;

  /// 返回当前 Bearer 令牌；为空时匿名请求。
  final String? Function()? tokenProvider;

  static const Duration _timeout = Duration(seconds: 15);

  /// GET /api/voice/live（匿名可读，含 viewerSoftCap:20）。
  Future<List<LiveStreamSummary>> list() async {
    final http.Response response = await _get('/api/voice/live');
    final Object? decoded = _decode(response);
    Object? list = decoded;
    if (decoded is Map<String, Object?>) {
      for (final String key in const <String>['streams', 'live', 'items', 'results', 'records']) {
        if (decoded[key] is List) {
          list = decoded[key];
          break;
        }
      }
    }
    if (list is! List) return const <LiveStreamSummary>[];
    return list
        .whereType<Map<Object?, Object?>>()
        .map((Object? e) => LiveStreamSummary.fromJson(Map<String, Object?>.from(e as Map)))
        .toList();
  }

  /// POST /api/voice/live {title, channelId?} → 201 `{liveId, room}`。
  Future<LiveCredentials> startBroadcast({
    required String title,
    String? channelId,
  }) async {
    final http.Response response = await _post(
      '/api/voice/live',
      <String, Object?>{'title': title, if (channelId != null) 'channelId': channelId},
    );
    return _credentials(response);
  }

  /// 主播可发布令牌：`channelId` 直接作为 LiveKit 房间名。
  Future<LiveCredentials> publishToken({
    required String liveRoom,
    String? serverId,
  }) async {
    final http.Response response = await _post(
      '/api/voice/rtc/livekit-token',
      <String, Object?>{'serverId': serverId, 'channelId': liveRoom},
    );
    return _credentials(response);
  }

  /// 观看令牌：仅订阅。
  Future<LiveCredentials> watchToken(String liveId) async {
    final http.Response response = await _post('/api/voice/live/$liveId/token', const <String, Object?>{});
    return _credentials(response);
  }

  /// PATCH /api/voice/live/{id} 结束直播（主播/管理员）。
  Future<void> endBroadcast(String liveId) async {
    await _patch('/api/voice/live/$liveId', const <String, Object?>{});
  }

  Future<http.Response> _get(String path) async {
    try {
      return await _client
          .get(Uri.parse('$siteBaseUrl$path'), headers: _headers())
          .timeout(_timeout);
    } on http.ClientException catch (err) {
      throw ApiFailure(code: 'network', message: '网络不可用，请检查连接后重试', cause: err);
    }
  }

  Future<http.Response> _post(String path, Map<String, Object?> body) async {
    try {
      return await _client
          .post(Uri.parse('$siteBaseUrl$path'), headers: _headers(), body: jsonEncode(body))
          .timeout(_timeout);
    } on http.ClientException catch (err) {
      throw ApiFailure(code: 'network', message: '网络不可用，请检查连接后重试', cause: err);
    }
  }

  Future<http.Response> _patch(String path, Map<String, Object?> body) async {
    try {
      return await _client
          .patch(Uri.parse('$siteBaseUrl$path'), headers: _headers(), body: jsonEncode(body))
          .timeout(_timeout);
    } on http.ClientException catch (err) {
      throw ApiFailure(code: 'network', message: '网络不可用，请检查连接后重试', cause: err);
    }
  }

  Map<String, String> _headers() {
    final String? token = tokenProvider?.call();
    return <String, String>{
      'Content-Type': 'application/json',
      'X-Protocol-Version': '1',
      if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
    };
  }

  LiveCredentials _credentials(http.Response response) {
    if (response.statusCode == 401) {
      throw const ApiFailure(code: 'unauthorized', message: '登录已失效，请重新登录');
    }
    if (response.statusCode >= 400) {
      throw ApiFailure.fromHttpStatus(response.statusCode, cause: response);
    }
    final Object? decoded = _decode(response);
    if (decoded is! Map<String, Object?>) {
      throw const ApiFailure(code: 'protocol', message: '响应格式有误');
    }
    return LiveCredentials.fromJson(decoded);
  }

  Object? _decode(http.Response response) {
    try {
      return jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
    } on FormatException {
      return null;
    }
  }

  void close() => _client.close();
}
