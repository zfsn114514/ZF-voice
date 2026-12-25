/// 远端 HTTP 传输层抽象与基于 `dart:io` 的默认实现。
///
/// 设计约束：
/// - 不引入第三方 HTTP 包（`pubspec.yaml` 仅依赖 Flutter SDK）；
/// - 不跟随重定向（防止 Bearer 凭据被转发到非预期主机）；
/// - 拒绝无效 TLS 证书（不回退到明文或跳过校验）；
/// - JSON 响应体有大小上限，避免异常服务端耗尽客户端内存；
/// - 可注入自定义 [ApiTransport] 以便单元测试不访问真实网络。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// 默认单次 JSON 响应体上限（8 MiB）。
const int defaultMaxJsonResponseBytes = 8 * 1024 * 1024;

/// 传输层失败类别；由 [ApiTransportException] 携带，映射逻辑见 `error_envelope.dart`。
enum ApiTransportErrorKind {
  /// 连接失败、DNS 失败、连接被重置等。
  network,

  /// 连接/读取超时。
  timeout,

  /// TLS 握手或证书校验失败。
  tls,

  /// 响应体超过调用方设定上限。
  responseTooLarge,

  /// 非预期的 HTTP 协议层错误。
  protocol,
}

/// 传输层异常（不包含 URL、凭据或响应正文，可安全用于映射为脱敏 [ApiFailure]）。
class ApiTransportException implements Exception {
  const ApiTransportException(this.kind, {this.cause});

  final ApiTransportErrorKind kind;
  final Object? cause;

  @override
  String toString() => 'ApiTransportException($kind)';
}

/// 单次已组装完成的 HTTP 请求。
class ApiHttpRequest {
  const ApiHttpRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required this.timeout,
    this.bodyBytes,
    this.maxResponseBytes = defaultMaxJsonResponseBytes,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final List<int>? bodyBytes;
  final Duration timeout;
  final int maxResponseBytes;
}

/// 缓冲式响应（用于 JSON API）。
class ApiHttpResponse {
  const ApiHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
  });

  final int statusCode;

  /// 头部名统一为小写。
  final Map<String, String> headers;
  final Uint8List bodyBytes;
}

/// 流式响应（用于附件下载：正文不整体载入内存）。
class ApiHttpStreamResponse {
  const ApiHttpStreamResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
    required this.cancel,
  });

  final int statusCode;

  /// 头部名统一为小写。
  final Map<String, String> headers;
  final Stream<List<int>> body;

  /// 取消并丢弃剩余正文（释放连接）。
  final Future<void> Function() cancel;
}

/// 可替换的 HTTP 传输接口。
abstract interface class ApiTransport {
  /// 发送请求并缓冲完整响应体（超过 [ApiHttpRequest.maxResponseBytes] 抛
  /// [ApiTransportException]）。
  Future<ApiHttpResponse> send(ApiHttpRequest request);

  /// 发送请求并返回流式响应体，用于大文件下载。
  Future<ApiHttpStreamResponse> open(ApiHttpRequest request);

  /// 释放底层连接池。
  void close();
}

/// 基于 `dart:io` [HttpClient] 的默认实现。
class IoApiTransport implements ApiTransport {
  IoApiTransport({HttpClient? client}) : _client = client ?? HttpClient() {
    // 明确拒绝无效证书；不提供跳过校验的开关。
    _client.badCertificateCallback = _rejectCertificate;
    _client.userAgent = 'ZFVoiceClient/0.1.0';
  }

  final HttpClient _client;

  static bool _rejectCertificate(X509Certificate certificate, String host, int port) => false;

  @override
  Future<ApiHttpResponse> send(ApiHttpRequest request) async {
    HttpClientRequest? httpRequest;
    try {
      httpRequest = await _openRequest(request);
      final HttpClientResponse response = await httpRequest.close().timeout(request.timeout);
      final Uint8List bytes = await _readLimited(response, request.maxResponseBytes)
          .timeout(request.timeout);
      return ApiHttpResponse(
        statusCode: response.statusCode,
        headers: headersToMap(response.headers),
        bodyBytes: bytes,
      );
    } on ApiTransportException {
      rethrow;
    } on TimeoutException catch (error) {
      httpRequest?.abort();
      throw ApiTransportException(ApiTransportErrorKind.timeout, cause: error);
    } on HandshakeException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.tls, cause: error);
    } on TlsException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.tls, cause: error);
    } on SocketException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.network, cause: error);
    } on HttpException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.protocol, cause: error);
    } on IOException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.network, cause: error);
    }
  }

  @override
  Future<ApiHttpStreamResponse> open(ApiHttpRequest request) async {
    try {
      final HttpClientRequest httpRequest = await _openRequest(request);
      final HttpClientResponse response = await httpRequest.close().timeout(request.timeout);
      return ApiHttpStreamResponse(
        statusCode: response.statusCode,
        headers: headersToMap(response.headers),
        body: response,
        cancel: () => _cancelResponse(response),
      );
    } on ApiTransportException {
      rethrow;
    } on TimeoutException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.timeout, cause: error);
    } on HandshakeException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.tls, cause: error);
    } on TlsException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.tls, cause: error);
    } on SocketException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.network, cause: error);
    } on HttpException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.protocol, cause: error);
    } on IOException catch (error) {
      throw ApiTransportException(ApiTransportErrorKind.network, cause: error);
    }
  }

  @override
  void close() {
    _client.close(force: true);
  }

  Future<HttpClientRequest> _openRequest(ApiHttpRequest request) async {
    final HttpClientRequest httpRequest =
        await _client.openUrl(request.method, request.uri).timeout(request.timeout);
    httpRequest.followRedirects = false;
    httpRequest.maxRedirects = 0;
    request.headers.forEach((String name, String value) {
      httpRequest.headers.set(name, value, preserveHeaderCase: true);
    });
    final List<int>? body = request.bodyBytes;
    if (body != null) {
      httpRequest.contentLength = body.length;
      httpRequest.add(body);
    } else {
      httpRequest.contentLength = 0;
    }
    return httpRequest;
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

  static Future<void> _cancelResponse(HttpClientResponse response) async {
    try {
      final Socket socket = await response.detachSocket();
      socket.destroy();
    } on Object {
      // 响应体已被消费或连接已关闭时忽略。
    }
  }

  /// 将 [HttpHeaders] 展平为小写键的单值映射。
  static Map<String, String> headersToMap(HttpHeaders headers) {
    final Map<String, String> result = <String, String>{};
    headers.forEach((String name, List<String> values) {
      result[name.toLowerCase()] = values.join(', ');
    });
    return result;
  }
}
