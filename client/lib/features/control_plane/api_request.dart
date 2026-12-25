/// API 请求规格、鉴权/幂等要求与本地参数校验辅助。
library;

import 'dart:async';

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';

/// 单次 API 请求的鉴权方式。
enum AuthRequirement {
  /// 不发送 `Authorization`（public 端点）。
  none,

  /// 有会话令牌则携带，否则作为访客（`authenticated-or-guest` 等）。
  optional,

  /// 必须携带有效会话令牌；缺失时本地直接返回 `unauthorized`。
  required,

  /// 使用 [ApiRequestSpec.bearerToken]（enrollment / host token 等非会话凭据）。
  bearer,
}

/// 幂等键要求（契约 `x-idempotency`）。
enum IdempotencyRequirement {
  /// 不适用；不发送 `Idempotency-Key`。
  notApplicable,

  /// 重复执行天然幂等（心跳、登出、直播结束）；不发送 `Idempotency-Key`。
  notRequired,

  /// 必须发送 UUIDv7 `Idempotency-Key`；未提供时由客户端生成。
  required,
}

/// 一次远端 API 调用规格。`path` 必须包含 `/v1` 前缀且路径参数已校验。
class ApiRequestSpec {
  const ApiRequestSpec({
    required this.method,
    required this.path,
    this.query = const <String, String>{},
    this.body,
    this.headers = const <String, String>{},
    this.auth = AuthRequirement.required,
    this.idempotency = IdempotencyRequirement.notApplicable,
    this.idempotencyKey,
    this.bearerToken,
    this.timeout,
  });

  final String method;
  final String path;
  final Map<String, String> query;
  final Object? body;
  final Map<String, String> headers;
  final AuthRequirement auth;
  final IdempotencyRequirement idempotency;
  final String? idempotencyKey;
  final String? bearerToken;
  final Duration? timeout;
}

/// 请求执行函数：延迟构建请求规格，使参数校验失败也能统一转换为
/// `ResultFailure(validation_error)` 而非抛出异常。
///
/// [onHeaders] 可选：收到 HTTP 响应（任意状态码）时回调小写键响应头，
/// 供需要读取非契约响应头（如 `X-Attachment-Delete-Token`）的端点使用。
typedef ApiCaller = Future<Result<T>> Function<T>(
  ApiRequestSpec Function() buildSpec,
  T Function(Object? raw) parse, {
  void Function(Map<String, String> headers)? onHeaders,
});

/// API 层本地参数校验失败（映射为 `validation_error`，不发送请求）。
class ApiValidationException implements Exception {
  const ApiValidationException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 校验路径/请求体中的 UUIDv7 并原样返回。
String requireUuid(String value, String name) {
  if (!isUuidV7(value)) {
    throw ApiValidationException('$name 必须是 UUIDv7');
  }
  return value;
}

/// 校验必填字符串的长度范围并原样返回。
String requireLength(String value, String name, {required int min, required int max}) {
  if (value.length < min || value.length > max) {
    throw ApiValidationException('$name 长度必须在 $min..$max 之间');
  }
  return value;
}

/// 校验可空字符串（提供时）的长度上限。
String? optionalLength(String? value, String name, {required int max}) {
  if (value != null && value.length > max) {
    throw ApiValidationException('$name 长度不能超过 $max');
  }
  return value;
}

/// 校验 SHA-256 小写十六进制摘要。
String requireSha256Hex(String value, String name) {
  if (!isSha256Hex(value)) {
    throw ApiValidationException('$name 必须是 64 位小写十六进制 SHA-256');
  }
  return value;
}

/// 校验 MIME 类型并原样返回。
String requireMimeType(String value, String name) {
  if (!isMimeType(value)) {
    throw ApiValidationException('$name 不是合法的 MIME 类型');
  }
  return value;
}

/// 校验字符串列表中的每一项均为 UUIDv7。
List<String> requireUuidList(List<String> values, String name, {int? maxItems}) {
  if (maxItems != null && values.length > maxItems) {
    throw ApiValidationException('$name 最多包含 $maxItems 项');
  }
  for (final String value in values) {
    requireUuid(value, name);
  }
  return values;
}

/// 构建分页查询参数：`cursor` 不透明（不得解析），`limit` 范围 1..100。
Map<String, String> pageQuery({String? cursor, int? limit}) {
  final Map<String, String> query = <String, String>{};
  if (cursor != null) {
    if (cursor.length < 4 || cursor.length > 2048) {
      throw const ApiValidationException('cursor 长度必须在 4..2048 之间');
    }
    query['cursor'] = cursor;
  }
  if (limit != null) {
    if (limit < Contract.minPageLimit || limit > Contract.maxPageLimit) {
      throw const ApiValidationException('limit 必须在 1..100 之间');
    }
    query['limit'] = '$limit';
  }
  return query;
}
