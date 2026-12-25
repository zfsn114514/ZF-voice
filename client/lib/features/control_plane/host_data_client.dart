/// 服主主机文件数据面客户端（`/v1/host/*`，7 个端点）。
///
/// 附件正文直连服主主机 HTTPS，不经 Worker/KV/Tunnel 中转：
/// - 上传相关端点使用控制平面签发的短期 `uploadToken`（`Authorization: Bearer`）；
/// - 下载/删除使用短期令牌：[attachmentToken] 作为默认凭据（如会话令牌），
///   删除时可用 `deleteToken` 显式覆盖为 Worker 下发的删除令牌；
/// - 分块上传携带 `X-Chunk-Sha256`，创建会话与完成上传携带 `Idempotency-Key`；
/// - 下载支持单个 `Range: bytes=start-end`，返回流式响应避免整文件入内存。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/error_envelope.dart';
import 'package:zfvoice_client/features/control_plane/json_request.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';
import 'package:zfvoice_client/features/control_plane/uuid_v7.dart';

/// 单个 HTTP `Range` 请求（契约 `^bytes=[0-9]*-[0-9]*$`）。
class HttpByteRange {
  const HttpByteRange({this.start, this.end});

  /// `bytes=start-`（从 [start] 到文件末尾）。
  const HttpByteRange.fromOffset(this.start) : end = null;

  /// `bytes=-end`（末尾 [end] 字节）。
  const HttpByteRange.suffix(this.end) : start = null;

  final int? start;
  final int? end;

  /// 校验范围合法性；合法返回 null。
  String? validationError() {
    if (start == null && end == null) {
      return 'Range 至少需要 start 或 end';
    }
    if (start != null && start! < 0) {
      return 'Range start 不能为负数';
    }
    if (end != null && end! < 0) {
      return 'Range end 不能为负数';
    }
    if (start != null && end != null && start! > end!) {
      return 'Range start 不能大于 end';
    }
    return null;
  }

  String toHeaderValue() => 'bytes=${start ?? ''}-${end ?? ''}';
}

/// 流式下载响应（状态码 200 或 206）。
class DownloadResponse {
  const DownloadResponse({
    required this.statusCode,
    required this.meta,
    required this.etag,
    required this.acceptRanges,
    required this.contentRange,
    required this.contentLength,
    required this.contentType,
    required this.contentDisposition,
    required this.body,
    required this.cancel,
  });

  final int statusCode;
  final ResponseMeta meta;
  final String? etag;
  final String? acceptRanges;

  /// 206 时为 `bytes start-end/total`。
  final String? contentRange;
  final int? contentLength;
  final String? contentType;
  final String? contentDisposition;

  /// 文件正文字节流（调用方必须消费或调用 [cancel]）。
  final Stream<List<int>> body;

  /// 取消并丢弃剩余正文、释放连接。
  final Future<void> Function() cancel;

  bool get isPartial => statusCode == 206;
}

/// 主机文件数据面客户端。
class HostDataClient {
  HostDataClient({
    required String uploadUrl,
    required this.uploadToken,
    String? Function()? attachmentToken,
    ApiTransport? transport,
    this.defaultTimeout = const Duration(seconds: 30),
    this.chunkTimeout = const Duration(minutes: 5),
    this.downloadTimeout = const Duration(seconds: 30),
    this.onMeta,
    String Function()? idempotencyKeyGenerator,
    String Function()? requestIdGenerator,
  })  : _endpoint = _HostEndpoint.parse(uploadUrl),
        _attachmentToken = attachmentToken,
        _transport = transport ?? IoApiTransport(),
        _idempotencyKeyGenerator = idempotencyKeyGenerator ?? _defaultUuidV7,
        _requestIdGenerator = requestIdGenerator ?? _defaultUuidV7;

  /// 从控制平面签发的上传授权构造（[attachmentToken] 需另行提供，例如会话令牌）。
  factory HostDataClient.fromAuthorization(
    UploadAuthorization authorization, {
    String? Function()? attachmentToken,
    ApiTransport? transport,
    Duration defaultTimeout = const Duration(seconds: 30),
    Duration chunkTimeout = const Duration(minutes: 5),
    Duration downloadTimeout = const Duration(seconds: 30),
    void Function(ResponseMeta meta)? onMeta,
    String Function()? idempotencyKeyGenerator,
    String Function()? requestIdGenerator,
  }) {
    return HostDataClient(
      uploadUrl: authorization.uploadUrl,
      uploadToken: authorization.uploadToken,
      attachmentToken: attachmentToken,
      transport: transport,
      defaultTimeout: defaultTimeout,
      chunkTimeout: chunkTimeout,
      downloadTimeout: downloadTimeout,
      onMeta: onMeta,
      idempotencyKeyGenerator: idempotencyKeyGenerator,
      requestIdGenerator: requestIdGenerator,
    );
  }

  /// 短期单用途上传授权令牌（只用于 `/v1/host/uploads*`）。
  final String uploadToken;

  final Duration defaultTimeout;

  /// 分块 `PUT` 超时（16 MiB 分块在慢速链路上可能超过默认超时）。
  final Duration chunkTimeout;
  final Duration downloadTimeout;
  final void Function(ResponseMeta meta)? onMeta;

  final _HostEndpoint _endpoint;
  final String? Function()? _attachmentToken;
  final ApiTransport _transport;
  final String Function() _idempotencyKeyGenerator;
  final String Function() _requestIdGenerator;

  /// 释放底层传输连接池。
  void close() {
    _transport.close();
  }

  /// `POST /v1/host/uploads`：创建上传会话（幂等键必填）。
  Future<Result<UploadSession>> createUploadSession(
    CreateUploadSessionRequest request, {
    String? idempotencyKey,
  }) {
    final String? problem = _validateUploadFields(
      filename: request.filename,
      mimeType: request.mimeType,
      totalBytes: request.totalBytes,
      sha256Hex: request.sha256Hex,
    );
    if (problem != null) {
      return _invalid<UploadSession>(problem);
    }
    return _sendJson<UploadSession>(
      method: 'POST',
      path: '/v1/host/uploads',
      bearer: uploadToken,
      body: request.toJson(),
      requiresIdempotency: true,
      idempotencyKey: idempotencyKey,
      parse: (Object? raw) => UploadSession.fromJson(raw, path: 'uploadSession'),
    );
  }

  /// `GET /v1/host/uploads/{uploadSessionId}`：查询会话与 `receivedChunkIndexes`（用于续传）。
  Future<Result<UploadSession>> getUploadSession(String uploadSessionId) {
    if (!isUuidV7(uploadSessionId)) {
      return _invalid<UploadSession>('uploadSessionId 必须是 UUIDv7');
    }
    return _sendJson<UploadSession>(
      method: 'GET',
      path: '/v1/host/uploads/$uploadSessionId',
      bearer: uploadToken,
      parse: (Object? raw) => UploadSession.fromJson(raw, path: 'uploadSession'),
    );
  }

  /// `DELETE /v1/host/uploads/{uploadSessionId}`：中止上传并清理临时文件。
  Future<Result<void>> abortUpload(String uploadSessionId) {
    if (!isUuidV7(uploadSessionId)) {
      return _invalid<void>('uploadSessionId 必须是 UUIDv7');
    }
    return _sendJson<void>(
      method: 'DELETE',
      path: '/v1/host/uploads/$uploadSessionId',
      bearer: uploadToken,
      parse: (Object? _) {},
    );
  }

  /// `PUT /v1/host/uploads/{uploadSessionId}/chunks/{chunkIndex}`：上传单个分块。
  ///
  /// 请求体为原始字节，必须携带与 [bytes] 一致的 `X-Chunk-Sha256`；
  /// 分块幂等由块索引 + 摘要保证，不使用 `Idempotency-Key`。
  Future<Result<UploadChunkResult>> uploadChunk(
    String uploadSessionId,
    int chunkIndex,
    List<int> bytes, {
    required String sha256Hex,
    Duration? timeout,
  }) {
    if (!isUuidV7(uploadSessionId)) {
      return _invalid<UploadChunkResult>('uploadSessionId 必须是 UUIDv7');
    }
    if (chunkIndex < 0 || chunkIndex > Contract.maxChunkIndex) {
      return _invalid<UploadChunkResult>('chunkIndex 必须在 0..${Contract.maxChunkIndex} 之间');
    }
    if (!isSha256Hex(sha256Hex)) {
      return _invalid<UploadChunkResult>('X-Chunk-Sha256 必须是 64 位小写十六进制');
    }
    if (bytes.length > Contract.maxChunkBytes) {
      return _invalid<UploadChunkResult>('分块大小超过 16 MiB 上限');
    }
    if (uploadToken.isEmpty) {
      return _unauthorized<UploadChunkResult>();
    }
    final Map<String, String> headers = <String, String>{
      'Accept': 'application/json',
      ContractHeaders.protocolVersion: Contract.protocolVersion,
      ContractHeaders.requestId: _requestIdGenerator(),
      ContractHeaders.authorization: 'Bearer $uploadToken',
      ContractHeaders.chunkSha256: sha256Hex,
      'Content-Type': 'application/octet-stream',
    };
    return sendJsonRequest<UploadChunkResult>(
      transport: _transport,
      method: 'PUT',
      uri: _uri('/v1/host/uploads/$uploadSessionId/chunks/$chunkIndex'),
      headers: headers,
      bodyBytes: bytes,
      timeout: timeout ?? chunkTimeout,
      parse: (Object? raw) => UploadChunkResult.fromJson(raw, path: 'uploadChunk'),
      onMeta: onMeta,
    );
  }

  /// `POST /v1/host/uploads/{uploadSessionId}/complete`：校验总大小与 SHA-256 后提交。
  Future<Result<UploadCompleteResult>> completeUpload(
    String uploadSessionId,
    CompleteUploadRequest request, {
    String? idempotencyKey,
  }) {
    if (!isUuidV7(uploadSessionId)) {
      return _invalid<UploadCompleteResult>('uploadSessionId 必须是 UUIDv7');
    }
    final String? problem = _validateUploadFields(
      filename: request.filename,
      mimeType: request.mimeType,
      totalBytes: request.totalBytes,
      sha256Hex: request.sha256Hex,
    );
    if (problem != null) {
      return _invalid<UploadCompleteResult>(problem);
    }
    return _sendJson<UploadCompleteResult>(
      method: 'POST',
      path: '/v1/host/uploads/$uploadSessionId/complete',
      bearer: uploadToken,
      body: request.toJson(),
      requiresIdempotency: true,
      idempotencyKey: idempotencyKey,
      parse: (Object? raw) => UploadCompleteResult.fromJson(raw, path: 'uploadComplete'),
    );
  }

  /// `GET /v1/host/attachments/{attachmentId}`：流式下载附件（可选单个 Range）。
  ///
  /// 200/206 时返回 [DownloadResponse]（正文流需调用方消费）；其余状态解析
  /// 契约错误信封后返回失败（如 416 `range_not_satisfiable`）。
  Future<Result<DownloadResponse>> downloadAttachment(
    String attachmentId, {
    HttpByteRange? range,
  }) async {
    if (!isUuidV7(attachmentId)) {
      return _invalid<DownloadResponse>('attachmentId 必须是 UUIDv7');
    }
    if (range != null) {
      final String? problem = range.validationError();
      if (problem != null) {
        return _invalid<DownloadResponse>(problem);
      }
    }
    final String token = _attachmentToken?.call() ?? '';
    if (token.isEmpty) {
      return _unauthorized<DownloadResponse>();
    }
    final Uri uri = _uri('/v1/host/attachments/$attachmentId');
    final Map<String, String> headers = <String, String>{
      'Accept': '*/*',
      ContractHeaders.protocolVersion: Contract.protocolVersion,
      ContractHeaders.requestId: _requestIdGenerator(),
      ContractHeaders.authorization: 'Bearer $token',
      if (range != null) ContractHeaders.range: range.toHeaderValue(),
    };
    final ApiHttpStreamResponse response;
    try {
      response = await _transport.open(
        ApiHttpRequest(
          method: 'GET',
          uri: uri,
          headers: headers,
          timeout: downloadTimeout,
        ),
      );
    } on ApiTransportException catch (error) {
      return ResultFailure<DownloadResponse>(apiFailureFromTransport(error));
    }

    onMeta?.call(ResponseMeta.fromHeaders(response.headers));

    if (response.statusCode == 200 || response.statusCode == 206) {
      final Map<String, String> responseHeaders = response.headers;
      return ResultSuccess<DownloadResponse>(
        DownloadResponse(
          statusCode: response.statusCode,
          meta: ResponseMeta.fromHeaders(responseHeaders),
          etag: responseHeaders['etag'],
          acceptRanges: responseHeaders['accept-ranges'],
          contentRange: responseHeaders['content-range'],
          contentLength: int.tryParse(responseHeaders['content-length'] ?? ''),
          contentType: responseHeaders['content-type'],
          contentDisposition: responseHeaders['content-disposition'],
          body: response.body,
          cancel: response.cancel,
        ),
      );
    }

    final Uint8List errorBody;
    try {
      errorBody = await _readLimited(response.body, 1024 * 1024);
    } on ApiTransportException catch (error) {
      await response.cancel();
      return ResultFailure<DownloadResponse>(apiFailureFromTransport(error));
    }
    await response.cancel();
    return ResultFailure<DownloadResponse>(
      apiFailureFromEnvelope(
        statusCode: response.statusCode,
        bodyBytes: errorBody,
        headers: response.headers,
      ),
    );
  }

  /// `DELETE /v1/host/attachments/{attachmentId}`：删除附件并释放配额（上传者或管理员）。
  ///
  /// [deleteToken] 为 Worker 通过 `X-Attachment-Delete-Token` 下发的短期删除令牌；
  /// 提供时以 `Authorization: Bearer` 提交并覆盖 [attachmentToken]。主机数据面
  /// 只接受删除令牌（不接收 `?download_token=` 查询参数，下载令牌也不能用于删除）。
  Future<Result<void>> deleteAttachment(
    String attachmentId, {
    String? deleteToken,
  }) {
    if (!isUuidV7(attachmentId)) {
      return _invalid<void>('attachmentId 必须是 UUIDv7');
    }
    final String token = deleteToken ?? _attachmentToken?.call() ?? '';
    if (token.isNotEmpty && !_isValidBearerToken(token)) {
      return _invalid<void>('附件删除令牌格式非法');
    }
    return _sendJson<void>(
      method: 'DELETE',
      path: '/v1/host/attachments/$attachmentId',
      bearer: token,
      parse: (Object? _) {},
    );
  }

  /// Bearer 令牌必须是单个可放进 HTTP 头的可见 ASCII 字符串（不含空白/控制字符）。
  static bool _isValidBearerToken(String token) {
    if (token.isEmpty || token.length > 4096) {
      return false;
    }
    for (int i = 0; i < token.length; i += 1) {
      final int code = token.codeUnitAt(i);
      if (code <= 0x20 || code >= 0x7f) {
        return false;
      }
    }
    return true;
  }

  Future<Result<T>> _sendJson<T>({
    required String method,
    required String path,
    required String bearer,
    Object? body,
    bool requiresIdempotency = false,
    String? idempotencyKey,
    Duration? timeout,
    required T Function(Object? raw) parse,
  }) async {
    if (bearer.isEmpty) {
      return _unauthorized<T>();
    }
    String? key;
    if (requiresIdempotency) {
      final String candidate = idempotencyKey ?? _idempotencyKeyGenerator();
      if (!isUuidV7(candidate)) {
        return _invalid<T>('幂等键必须是 UUIDv7');
      }
      key = candidate;
    }
    final Map<String, String> headers = <String, String>{
      'Accept': 'application/json',
      ContractHeaders.protocolVersion: Contract.protocolVersion,
      ContractHeaders.requestId: _requestIdGenerator(),
      ContractHeaders.authorization: 'Bearer $bearer',
      if (key != null) ContractHeaders.idempotencyKey: key,
    };
    Uint8List? bodyBytes;
    if (body != null) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
      bodyBytes = encodeJsonBody(body);
    }
    return sendJsonRequest<T>(
      transport: _transport,
      method: method,
      uri: _uri(path),
      headers: headers,
      bodyBytes: bodyBytes,
      timeout: timeout ?? defaultTimeout,
      parse: parse,
      onMeta: onMeta,
    );
  }

  Uri _uri(String path) => _endpoint.resolve(path);

  static String _defaultUuidV7() => generateUuidV7();

  static String? _validateUploadFields({
    required String filename,
    required String mimeType,
    required int totalBytes,
    required String sha256Hex,
  }) {
    if (filename.isEmpty || filename.length > Contract.maxFileNameLength) {
      return 'filename 长度必须在 1..${Contract.maxFileNameLength} 之间';
    }
    if (!isMimeType(mimeType)) {
      return 'mimeType 不是合法的 MIME 类型';
    }
    if (totalBytes < 0 || totalBytes > Contract.maxAttachmentBytes) {
      return 'totalBytes 必须在 0..${Contract.maxAttachmentBytes} 之间';
    }
    if (!isSha256Hex(sha256Hex)) {
      return 'sha256Hex 必须是 64 位小写十六进制';
    }
    return null;
  }

  static Future<Result<T>> _invalid<T>(String message) {
    return Future<Result<T>>.value(
      ResultFailure<T>(ApiFailure(code: ContractErrorCodes.validationError, message: message)),
    );
  }

  static Future<Result<T>> _unauthorized<T>() {
    return Future<Result<T>>.value(
      const ResultFailure<Never>(ApiFailure(code: ContractErrorCodes.unauthorized, message: '缺少访问凭据')),
    );
  }

  static Future<Uint8List> _readLimited(Stream<List<int>> stream, int limit) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    await for (final List<int> chunk in stream) {
      if (builder.length + chunk.length > limit) {
        throw const ApiTransportException(ApiTransportErrorKind.responseTooLarge);
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }
}

/// `uploadUrl` 解析结果：仅保留主机源与可能存在的路径前缀。
class _HostEndpoint {
  const _HostEndpoint({
    required this.scheme,
    required this.host,
    required this.port,
    required this.prefix,
  });

  final String scheme;
  final String host;
  final int? port;

  /// 位于 `/v1/host/...` 之前的路径前缀（通常为空串）。
  final String prefix;

  static const String _uploadsSuffix = '/v1/host/uploads';

  factory _HostEndpoint.parse(String uploadUrl) {
    final Uri uri = Uri.tryParse(uploadUrl) ?? Uri();
    final String scheme = uri.scheme.toLowerCase();
    final String host = uri.host.toLowerCase();
    final bool loopback = host == 'localhost' || host == '127.0.0.1' || host == '::1';
    if (host.isEmpty || !(scheme == 'https' || (scheme == 'http' && loopback))) {
      throw ArgumentError('uploadUrl 必须使用 https（仅回环地址允许 http 用于本地开发）');
    }
    if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      throw ArgumentError('uploadUrl 不得包含凭据、查询串或片段');
    }
    if (!uri.path.endsWith(_uploadsSuffix)) {
      throw ArgumentError('uploadUrl 必须指向 /v1/host/uploads');
    }
    final String prefix = uri.path.substring(0, uri.path.length - _uploadsSuffix.length);
    return _HostEndpoint(
      scheme: scheme,
      host: host,
      port: uri.hasPort ? uri.port : null,
      prefix: prefix,
    );
  }

  Uri resolve(String path) => Uri(
        scheme: scheme,
        host: host,
        port: port,
        path: '$prefix$path',
      );
}
