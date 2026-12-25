/// 单次 JSON API 请求的统一执行流程：传输 → 错误信封 → JSON 解析 → 模型解析。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/error_envelope.dart';
import 'package:zfvoice_client/features/control_plane/json.dart';

/// 执行一次 JSON 请求并把所有失败统一映射为 [ResultFailure]。
///
/// - 传输异常 → `network_error` / `invalid_response`；
/// - 非 2xx → 解析契约错误信封（`apiFailureFromEnvelope`）；
/// - 2xx 但正文不是合法 UTF-8 JSON 或不符合模型 → `invalid_response`；
/// - 204 等空正文以 `null` 传给 [parse]；
/// - [onHeaders] 在收到响应后、判断状态码前调用（小写键响应头）。
Future<Result<T>> sendJsonRequest<T>({
  required ApiTransport transport,
  required String method,
  required Uri uri,
  required Map<String, String> headers,
  required List<int>? bodyBytes,
  required Duration timeout,
  required T Function(Object? raw) parse,
  void Function(ResponseMeta meta)? onMeta,
  void Function(Map<String, String> headers)? onHeaders,
  int maxResponseBytes = defaultMaxJsonResponseBytes,
}) async {
  final ApiHttpResponse response;
  try {
    response = await transport.send(
      ApiHttpRequest(
        method: method,
        uri: uri,
        headers: headers,
        bodyBytes: bodyBytes,
        timeout: timeout,
        maxResponseBytes: maxResponseBytes,
      ),
    );
  } on ApiTransportException catch (error) {
    return ResultFailure<T>(apiFailureFromTransport(error));
  }

  onMeta?.call(ResponseMeta.fromHeaders(response.headers));
  onHeaders?.call(response.headers);

  if (response.statusCode < 200 || response.statusCode >= 300) {
    return ResultFailure<T>(
      apiFailureFromEnvelope(
        statusCode: response.statusCode,
        bodyBytes: response.bodyBytes,
        headers: response.headers,
      ),
    );
  }

  final Object? decoded;
  if (response.bodyBytes.isEmpty) {
    decoded = null;
  } else {
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: false));
    } on FormatException {
      return ResultFailure<T>(
        const ApiFailure(
          code: ContractErrorCodes.invalidResponse,
          message: '服务端响应不是合法的 UTF-8 JSON',
        ),
      );
    }
  }

  try {
    return ResultSuccess<T>(parse(decoded));
  } on ContractFormatException catch (error) {
    return ResultFailure<T>(error);
  } on FormatException {
    return ResultFailure<T>(
      const ApiFailure(
        code: ContractErrorCodes.invalidResponse,
        message: '服务端响应字段格式非法',
      ),
    );
  }
}

/// 将请求体编码为 UTF-8 JSON 字节；无法序列化时返回 null。
Uint8List? encodeJsonBody(Object? body) {
  if (body == null) {
    return null;
  }
  return Uint8List.fromList(utf8.encode(jsonEncode(body)));
}
