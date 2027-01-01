/// 直播 API（站点实测契约，spec 2.9 / FR-10）。
///
/// - 列表匿名可读；开播登记 → 201 `{liveId, room}`；
/// - 主播可发布令牌复用 `/api/voice/rtc/livekit-token`，`channelId` 即 LiveKit 房间名；
/// - 心跳 `POST /api/voice/live/{id}/heartbeat`，仅主播 / 管理员；
/// - 观看令牌 `canPublish=false / canSubscribe=true`；观众软上限 20，超限返回 429。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../core/errors.dart';
import 'live_policy.dart';

int _toInt(Object? value) =>
    value is int ? value : int.tryParse('$value') ?? 0;

class LiveStreamSummary implements LiveStreamSortable {
  const LiveStreamSummary({
    required this.id,
    required this.title,
    this.ownerName,
    this.ownerId,
    this.channelId,
    this.viewerCount = 0,
    this.viewerSoftCap = 20,
    this.room,
    this.cover,
    this.startedAt = 0,
    this.isLive = true,
  });

  final String id;
  final String title;
  final String? ownerName;
  final String? ownerId;
  final String? channelId;
  final int viewerCount;
  final int viewerSoftCap;
  final String? room;
  final String? cover;

  /// 开始时间戳（毫秒）；站点列表按 `started_at` 下发。
  @override
  final int startedAt;

  /// 广场排序标记：站点列表只返回直播中，保留字段以兼容带状态的响应。
  @override
  final bool isLive;

  factory LiveStreamSummary.fromJson(Map<String, Object?> json) {
    final String id =
        json['id']?.toString() ?? json['liveId']?.toString() ?? '';
    final int startedAt = _toInt(json['startedAt'] ?? json['started_at']);
    final int viewerCount =
        _toInt(json['viewerCount'] ?? json['viewerPeak']);
    final int softCap = _toInt(json['viewerSoftCap']);
    final Object? status = json['status'];
    return LiveStreamSummary(
      id: id,
      title: json['title']?.toString() ?? '',
      ownerName: json['ownerName']?.toString() ?? json['owner']?.toString(),
      ownerId: json['ownerId']?.toString(),
      channelId: json['channelId']?.toString(),
      viewerCount: viewerCount,
      viewerSoftCap: softCap == 0 ? 20 : softCap,
      room: json['room']?.toString(),
      cover: json['cover']?.toString(),
      startedAt: startedAt,
      isLive: status == null ? true : status.toString() == 'live',
    );
  }
}

class LiveCredentials {
  const LiveCredentials({
    required this.token,
    required this.room,
    this.livekitUrl,
    this.subscriber = false,
    this.viewerCount = 0,
  });

  final String token;
  final String room;
  final String? livekitUrl;
  final bool subscriber;
  final int viewerCount;

  factory LiveCredentials.fromJson(Map<String, Object?> json) => LiveCredentials(
        token: json['token']?.toString() ?? '',
        room: json['room']?.toString() ?? '',
        // 站点 /rtc/livekit-token 返回的字段名是 url（历史契约），
        // livekitUrl 是客户端别名——两边都要读，否则开播拿不到连接地址。
        livekitUrl: json['livekitUrl']?.toString() ?? json['url']?.toString(),
        subscriber: json['subscriber'] == true,
        viewerCount: _toInt(json['viewerCount']),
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
      for (final String key in const <String>[
        'streams',
        'live',
        'items',
        'results',
        'records'
      ]) {
        if (decoded[key] is List) {
          list = decoded[key];
          break;
        }
      }
    }
    if (list is! List) return const <LiveStreamSummary>[];
    final List<LiveStreamSummary> items = list
        .whereType<Map<Object?, Object?>>()
        .map((Object? e) =>
            LiveStreamSummary.fromJson(Map<String, Object?>.from(e as Map)))
        .toList();
    items.sort(LivePolicy.compareByLiveFirst);
    return items;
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

  /// 心跳上报：仅主播 / 管理员；401/403 由调用方识别。
  Future<void> heartbeat(String liveId) async {
    final http.Response response =
        await _post('/api/voice/live/$liveId/heartbeat', const <String, Object?>{});
    _throwIfFailure(response);
  }

  /// 观看令牌：仅订阅。429 观众上限原样抛给调用方。
  Future<LiveCredentials> watchToken(String liveId) async {
    final http.Response response =
        await _post('/api/voice/live/$liveId/token', const <String, Object?>{});
    return _credentials(response);
  }

  /// PATCH /api/voice/live/{id} 结束直播（主播/管理员）。
  Future<void> endBroadcast(String liveId) async {
    final http.Response response =
        await _patch('/api/voice/live/$liveId', const <String, Object?>{});
    _throwIfFailure(response);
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
    _throwIfFailure(response);
    final Object? decoded = _decode(response);
    if (decoded is! Map<String, Object?>) {
      throw const ApiFailure(code: 'protocol', message: '响应格式有误');
    }
    return LiveCredentials.fromJson(decoded);
  }

  void _throwIfFailure(http.Response response) {
    if (response.statusCode == 401) {
      throw const ApiFailure(code: 'unauthorized', message: '登录已失效，请重新登录');
    }
    if (response.statusCode == 403) {
      throw ApiFailure(
        code: 'forbidden',
        message: _serverMessage(response) ?? '没有执行此操作的权限',
        statusCode: 403,
        cause: response,
      );
    }
    if (response.statusCode == 429) {
      throw ApiFailure(
        code: 'rate_limited',
        message: _serverMessage(response) ?? LivePolicy.viewerLimitMessage,
        statusCode: 429,
        cause: response,
      );
    }
    if (response.statusCode >= 400) {
      throw ApiFailure.fromHttpStatus(
        response.statusCode,
        message: _serverMessage(response),
        cause: response,
      );
    }
  }

  /// 站点错误信封 `{ok:false, error:"msg"}`；兼容 `message` 字段。
  String? _serverMessage(http.Response response) {
    final Object? decoded = _decode(response);
    if (decoded is Map<String, Object?>) {
      final Object? error = decoded['error'];
      if (error is String && error.isNotEmpty) return error;
      final Object? message = decoded['message'];
      if (message is String && message.isNotEmpty) return message;
    }
    return null;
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
