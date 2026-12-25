/// 控制平面（Cloudflare Worker + D1）API 客户端。
///
/// 覆盖 `docs/contracts/paths/` 中 56 个控制平面端点（账户、OAuth、服务器、
/// 频道、LiveKit、聊天、附件授权、直播、资料）：
/// - 自动附加 `Authorization: Bearer`（来自 [SessionStore]）、
///   `X-Protocol-Version: 1`、`X-Request-Id` 与必需的 `Idempotency-Key`；
/// - 统一解析契约错误信封为 [ApiFailure]（含 `details`/`requestId`/`retryAfterSeconds`）；
/// - 全部方法返回 [Result]，不向调用方抛出网络或契约异常；
/// - 登录/注册/轮换/登出等操作自动维护 [SessionStore]。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/control_plane/attachments_api.dart';
import 'package:zfvoice_client/features/control_plane/auth_api.dart';
import 'package:zfvoice_client/features/control_plane/channels_api.dart';
import 'package:zfvoice_client/features/control_plane/chat_api.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/error_envelope.dart';
import 'package:zfvoice_client/features/control_plane/json_request.dart';
import 'package:zfvoice_client/features/control_plane/livekit_api.dart';
import 'package:zfvoice_client/features/control_plane/livestreams_api.dart';
import 'package:zfvoice_client/features/control_plane/oauth_api.dart';
import 'package:zfvoice_client/features/control_plane/profile_api.dart';
import 'package:zfvoice_client/features/control_plane/servers_api.dart';
import 'package:zfvoice_client/features/control_plane/session_store.dart';
import 'package:zfvoice_client/features/control_plane/uuid_v7.dart';

/// 控制平面 API 客户端。使用完毕应调用 [close] 释放连接池。
class ControlPlaneClient {
  ControlPlaneClient({
    required Uri baseUrl,
    ApiTransport? transport,
    SessionStore? sessionStore,
    this.defaultTimeout = Contract.defaultRequestTimeout,
    this.onMeta,
    String Function()? idempotencyKeyGenerator,
    String Function()? requestIdGenerator,
  })  : baseUrl = _normalizeBaseUrl(baseUrl),
        _transport = transport ?? IoApiTransport(),
        _sessionStore = sessionStore ?? InMemorySessionStore(),
        _idempotencyKeyGenerator = idempotencyKeyGenerator ?? _defaultUuidV7,
        _requestIdGenerator = requestIdGenerator ?? _defaultUuidV7 {
    auth = AuthApi(_execute, _sessionStore);
    oauth = OAuthApi(_execute, _sessionStore);
    servers = ServersApi(_execute);
    channels = ChannelsApi(_execute);
    liveKit = LiveKitApi(_execute);
    chat = ChatApi(_execute);
    attachments = AttachmentsApi(_execute);
    livestreams = LivestreamsApi(_execute);
    profile = ProfileApi(_execute);
  }

  /// 已规范化的控制平面基址（不含末尾斜杠，不含查询串/片段/凭据）。
  final Uri baseUrl;

  /// 默认单请求超时。
  final Duration defaultTimeout;

  /// 每次收到响应时回调（在解析错误之前），可用于更新限流状态。
  final void Function(ResponseMeta meta)? onMeta;

  final ApiTransport _transport;
  final SessionStore _sessionStore;
  final String Function() _idempotencyKeyGenerator;
  final String Function() _requestIdGenerator;

  late final AuthApi auth;
  late final OAuthApi oauth;
  late final ServersApi servers;
  late final ChannelsApi channels;
  late final LiveKitApi liveKit;
  late final ChatApi chat;
  late final AttachmentsApi attachments;
  late final LivestreamsApi livestreams;
  late final ProfileApi profile;

  /// 当前会话存储（Token 仅保存在内存中，不写日志）。
  SessionStore get sessionStore => _sessionStore;

  Future<Result<T>> _execute<T>(
    ApiRequestSpec Function() buildSpec,
    T Function(Object? raw) parse, {
    void Function(Map<String, String> headers)? onHeaders,
  }) async {
    final ApiRequestSpec spec;
    try {
      spec = buildSpec();
    } on ApiValidationException catch (error) {
      return ResultFailure<T>(
        ApiFailure(code: ContractErrorCodes.validationError, message: error.message),
      );
    }

    final String? sessionToken = _sessionStore.current?.sessionToken;
    final bool hasSession = sessionToken != null && sessionToken.isNotEmpty;
    if (spec.auth == AuthRequirement.required && !hasSession) {
      return ResultFailure<T>(
        const ApiFailure(code: ContractErrorCodes.unauthorized, message: '需要登录后使用该接口'),
      );
    }
    if (spec.auth == AuthRequirement.bearer &&
        (spec.bearerToken == null || spec.bearerToken!.isEmpty)) {
      return ResultFailure<T>(
        const ApiFailure(code: ContractErrorCodes.unauthorized, message: '缺少访问凭据'),
      );
    }

    String? idempotencyKey;
    if (spec.idempotency == IdempotencyRequirement.required) {
      final String candidate = spec.idempotencyKey ?? _idempotencyKeyGenerator();
      if (!isUuidV7(candidate)) {
        return ResultFailure<T>(
          const ApiFailure(code: ContractErrorCodes.validationError, message: '幂等键必须是 UUIDv7'),
        );
      }
      idempotencyKey = candidate;
    }

    final String? bearerToken;
    if (spec.auth == AuthRequirement.none) {
      bearerToken = null;
    } else if (spec.auth == AuthRequirement.bearer) {
      bearerToken = spec.bearerToken;
    } else {
      bearerToken = hasSession ? sessionToken : null;
    }

    final Map<String, String> headers = <String, String>{
      'Accept': 'application/json',
      ContractHeaders.protocolVersion: Contract.protocolVersion,
      ContractHeaders.requestId: _requestIdGenerator(),
      if (bearerToken != null) ContractHeaders.authorization: 'Bearer $bearerToken',
      if (idempotencyKey != null) ContractHeaders.idempotencyKey: idempotencyKey,
      ...spec.headers,
    };

    Uint8List? bodyBytes;
    if (spec.body != null) {
      try {
        bodyBytes = encodeJsonBody(spec.body);
      } on JsonUnsupportedObjectError {
        return ResultFailure<T>(
          const ApiFailure(code: ContractErrorCodes.validationError, message: '请求体无法序列化为 JSON'),
        );
      }
      headers['Content-Type'] = 'application/json; charset=utf-8';
    }

    return sendJsonRequest<T>(
      transport: _transport,
      method: spec.method,
      uri: _buildUri(spec.path, spec.query),
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: spec.timeout ?? defaultTimeout,
      parse: parse,
      onMeta: onMeta,
      onHeaders: onHeaders,
    );
  }

  Uri _buildUri(String path, Map<String, String> query) {
    final String fullPath = '${baseUrl.path}$path';
    return Uri(
      scheme: baseUrl.scheme,
      host: baseUrl.host,
      port: baseUrl.hasPort ? baseUrl.port : null,
      path: fullPath,
      queryParameters: query.isEmpty ? null : query,
    );
  }

  /// 释放底层传输连接池。
  void close() {
    _transport.close();
  }

  static String _defaultUuidV7() => generateUuidV7();

  /// 校验并规范化基址：必须为 `https://`（仅回环地址允许 `http://` 便于本地开发），
  /// 不得包含凭据、查询串或片段。
  static Uri _normalizeBaseUrl(Uri baseUrl) {
    final String scheme = baseUrl.scheme.toLowerCase();
    final String host = baseUrl.host.toLowerCase();
    final bool loopback = host == 'localhost' || host == '127.0.0.1' || host == '::1';
    if (host.isEmpty || !(scheme == 'https' || (scheme == 'http' && loopback))) {
      throw ArgumentError('控制平面基址必须使用 https（仅回环地址允许 http 用于本地开发）');
    }
    if (baseUrl.userInfo.isNotEmpty ||
        baseUrl.hasQuery ||
        baseUrl.hasFragment ||
        baseUrl.query.isNotEmpty ||
        baseUrl.fragment.isNotEmpty) {
      throw ArgumentError('控制平面基址不得包含凭据、查询串或片段');
    }
    String path = baseUrl.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return Uri(
      scheme: scheme,
      host: host,
      port: baseUrl.hasPort ? baseUrl.port : null,
      path: path,
    );
  }
}
