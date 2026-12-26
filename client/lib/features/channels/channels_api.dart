/// 站点频道 API（spec 2.8 / FR-06 / AC-10）：匿名可读公开频道，可选 Bearer。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../core/errors.dart';
import 'channel_models.dart';

class ChannelsApi {
  ChannelsApi({http.Client? client, required this.siteBaseUrl})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String siteBaseUrl;

  static const Duration _timeout = Duration(seconds: 15);

  /// GET /api/voice/channels；[token] 为空时匿名读取公开频道。
  Future<List<ChannelSummary>> fetchChannels({String? token}) async {
    final http.Response response;
    try {
      response = await _client
          .get(Uri.parse('$siteBaseUrl/api/voice/channels'), headers: <String, String>{
        if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
        'X-Protocol-Version': '1',
      }).timeout(_timeout);
    } on http.ClientException catch (err) {
      throw ApiFailure(code: 'network', message: '网络不可用，请检查连接后重试', cause: err);
    }

    if (response.statusCode == 401) {
      throw const ApiFailure(code: 'unauthorized', message: '登录已失效，请重新登录');
    }
    if (response.statusCode >= 400) {
      throw ApiFailure.fromHttpStatus(response.statusCode, cause: response);
    }

    final Object? decoded = _tryDecode(response);
    final Object? list = decoded is Map<String, Object?> ? decoded['channels'] : decoded;
    if (list is! List) return const <ChannelSummary>[];
    return list
        .whereType<Map<Object?, Object?>>()
        .map((Object? e) => ChannelSummary.fromJson(Map<String, Object?>.from(e as Map)))
        .toList();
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
