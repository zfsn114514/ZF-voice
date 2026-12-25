/// 契约错误信封、响应元信息与服务端头部解析。
///
/// 契约见 `docs/API_CONTRACT.md §1.6` 与 `docs/contracts/schemas/error.json`：
/// `{"error":{"code","message","details"?,"requestId"}}`。
library;

import 'dart:convert';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';

const int _maxErrorMessageLength = 512;
const int _maxErrorDetailsEntries = 32;
final RegExp _errorCodePattern = RegExp(r'^[a-z][a-z0-9_]{1,63}$');

/// 响应元信息（限流、请求关联 ID、协议版本与幂等重放标记）。
class ResponseMeta {
  const ResponseMeta({
    this.requestId,
    this.protocolVersion,
    this.rateLimitLimit,
    this.rateLimitRemaining,
    this.rateLimitReset,
    this.retryAfterSeconds,
    this.idempotencyReplayed = false,
  });

  /// `X-Request-Id`（服务端回显或生成）。
  final String? requestId;

  /// `X-Protocol-Version`。
  final int? protocolVersion;

  /// `X-RateLimit-Limit`。
  final int? rateLimitLimit;

  /// `X-RateLimit-Remaining`。
  final int? rateLimitRemaining;

  /// `X-RateLimit-Reset`（Unix 秒）。
  final int? rateLimitReset;

  /// `Retry-After`（秒，通常仅 429 出现）。
  final int? retryAfterSeconds;

  /// `Idempotency-Replayed: true` 表示本次响应重放了首次幂等结果。
  final bool idempotencyReplayed;

  /// 从响应头解析；头部名大小写不敏感。
  factory ResponseMeta.fromHeaders(Map<String, String> headers) {
    final Map<String, String> lower = <String, String>{};
    headers.forEach((String name, String value) {
      lower[name.toLowerCase()] = value;
    });
    return ResponseMeta(
      requestId: _nonEmpty(lower['x-request-id']),
      protocolVersion: int.tryParse(lower['x-protocol-version'] ?? ''),
      rateLimitLimit: int.tryParse(lower['x-ratelimit-limit'] ?? ''),
      rateLimitRemaining: int.tryParse(lower['x-ratelimit-remaining'] ?? ''),
      rateLimitReset: int.tryParse(lower['x-ratelimit-reset'] ?? ''),
      retryAfterSeconds: _parseRetryAfter(lower['retry-after']),
      idempotencyReplayed: (lower['idempotency-replayed'] ?? '').toLowerCase() == 'true',
    );
  }
}

int? _parseRetryAfter(String? raw) {
  if (raw == null) {
    return null;
  }
  final int? value = int.tryParse(raw.trim());
  if (value == null || value < 0 || value > 86400) {
    return null;
  }
  return value;
}

String? _nonEmpty(String? value) {
  if (value == null || value.isEmpty) {
    return null;
  }
  return value;
}

/// 将传输层异常映射为本地脱敏 [ApiFailure]（不含原始异常文本）。
ApiFailure apiFailureFromTransport(ApiTransportException error) {
  switch (error.kind) {
    case ApiTransportErrorKind.timeout:
      return const ApiFailure(
        code: ContractErrorCodes.networkError,
        message: '请求超时，请检查网络后重试',
      );
    case ApiTransportErrorKind.tls:
      return const ApiFailure(
        code: ContractErrorCodes.networkError,
        message: '安全连接失败，已中止请求',
      );
    case ApiTransportErrorKind.responseTooLarge:
      return const ApiFailure(
        code: ContractErrorCodes.invalidResponse,
        message: '服务端响应超过大小上限',
      );
    case ApiTransportErrorKind.protocol:
      return const ApiFailure(
        code: ContractErrorCodes.invalidResponse,
        message: 'HTTP 传输异常',
      );
    case ApiTransportErrorKind.network:
      return const ApiFailure(
        code: ContractErrorCodes.networkError,
        message: '网络不可用，请检查网络后重试',
      );
  }
}

/// 解析契约错误响应；无法解析时按 HTTP 状态码回退，并保留响应头中的
/// `requestId` / `Retry-After`。
///
/// - 未知错误码（合法小写蛇形标识）保留原码，保证前向兼容；
/// - 消息与 `details` 中的字符串统一脱敏并截断；
/// - `requestId` 优先取信封字段，非法或缺失时回退到 `X-Request-Id` 响应头。
ApiFailure apiFailureFromEnvelope({
  required int statusCode,
  required List<int> bodyBytes,
  required Map<String, String> headers,
}) {
  final ResponseMeta meta = ResponseMeta.fromHeaders(headers);
  final ApiFailure fallback = ApiFailure.fromHttpStatus(statusCode);
  final int? retryAfterSeconds = statusCode == 429 ? meta.retryAfterSeconds : null;

  Map<String, Object?>? errorObject;
  if (bodyBytes.isNotEmpty && bodyBytes.length <= 1024 * 1024) {
    try {
      final Object? decoded = jsonDecode(utf8.decode(bodyBytes, allowMalformed: false));
      if (decoded is Map) {
        final Object? rawError = decoded['error'];
        if (rawError is Map) {
          final Map<String, Object?> extracted = <String, Object?>{};
          rawError.forEach((Object? key, Object? value) {
            if (key is String) {
              extracted[key] = value;
            }
          });
          errorObject = extracted;
        }
      }
    } on FormatException {
      errorObject = null;
    }
  }

  final Object? rawCode = errorObject?['code'];
  final Object? rawMessage = errorObject?['message'];
  final Object? rawDetails = errorObject?['details'];
  final Object? rawRequestId = errorObject?['requestId'];

  final String code = rawCode is String && _errorCodePattern.hasMatch(rawCode)
      ? rawCode
      : fallback.code;
  final String message = rawMessage is String && rawMessage.trim().isNotEmpty
      ? redactSensitive(_truncate(rawMessage.trim(), _maxErrorMessageLength))
      : fallback.message;
  final String? requestId = rawRequestId is String && isUuidV7(rawRequestId)
      ? rawRequestId
      : meta.requestId;

  return ApiFailure(
    code: code,
    message: message,
    statusCode: statusCode,
    details: _sanitizeDetails(rawDetails),
    requestId: requestId,
    retryAfterSeconds: retryAfterSeconds,
  );
}

Map<String, Object?> _sanitizeDetails(Object? raw) {
  if (raw is! Map) {
    return const <String, Object?>{};
  }
  final Map<String, Object?> result = <String, Object?>{};
  raw.forEach((Object? key, Object? value) {
    if (result.length >= _maxErrorDetailsEntries || key is! String) {
      return;
    }
    if (value is String) {
      result[key] = redactSensitive(_truncate(value, _maxErrorMessageLength));
    } else if (value is num || value is bool || value == null) {
      result[key] = value;
    }
  });
  return result;
}

String _truncate(String value, int maxLength) {
  if (value.length <= maxLength) {
    return value;
  }
  return value.substring(0, maxLength);
}
