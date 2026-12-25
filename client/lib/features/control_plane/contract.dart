/// ZFVoice v1 跨平台 API 契约常量与轻量校验（docs/API_CONTRACT.md、docs/contracts/）。
///
/// 本文件只包含协议级常量与格式校验，不发送任何网络请求。
library;

/// 协议版本与各类上限，逐项对应 docs/contracts 中的冻结契约。
abstract final class Contract {
  static const String protocolVersion = '1';

  /// 单个附件最大字节数（十进制 5 GB）。
  static const int maxAttachmentBytes = 5000000000;

  /// Worker 上传授权 token 的固定分块大小（8 MiB）。
  static const int defaultChunkBytes = 8388608;
  static const int minChunkBytes = 1048576;
  static const int maxChunkBytes = 16777216;
  static const int maxChunkIndex = 596;

  static const int minPageLimit = 1;
  static const int defaultPageLimit = 20;
  static const int maxPageLimit = 100;

  static const int maxMessageLength = 500;
  static const int maxDisplayNameLength = 64;
  static const int maxPasswordLength = 256;
  static const int minPasswordLength = 12;
  static const int maxFileNameLength = 255;
  static const int maxTopicLength = 280;
  static const int maxLivestreamTitleLength = 120;
  static const int maxReportReasonLength = 280;

  /// LiveKit Token TTL：默认 600 秒，允许请求 60..900 秒。
  static const int defaultLiveKitTokenTtlSeconds = 600;
  static const int minLiveKitTokenTtlSeconds = 60;
  static const int maxLiveKitTokenTtlSeconds = 900;

  /// 上传授权 token TTL（由 Worker 固定签发 900 秒）。
  static const int uploadTokenTtlSeconds = 900;

  /// 幂等键保留期（24 小时）。
  static const int idempotencyTtlSeconds = 86400;

  /// 默认单请求超时；不适用于分块上传/下载（调用方可单独指定）。
  static const Duration defaultRequestTimeout = Duration(seconds: 20);
}

/// 契约头部名（`docs/contracts/conventions.json#/headers` 与 `docs/API_CONTRACT.md`）。
abstract final class ContractHeaders {
  static const String authorization = 'Authorization';
  static const String requestId = 'X-Request-Id';
  static const String idempotencyKey = 'Idempotency-Key';
  static const String protocolVersion = 'X-Protocol-Version';
  static const String protocolVersionMin = 'X-Protocol-Version-Min';
  static const String protocolVersionMax = 'X-Protocol-Version-Max';
  static const String rateLimitLimit = 'X-RateLimit-Limit';
  static const String rateLimitRemaining = 'X-RateLimit-Remaining';
  static const String rateLimitReset = 'X-RateLimit-Reset';
  static const String retryAfter = 'Retry-After';
  static const String chunkSha256 = 'X-Chunk-Sha256';

  /// 幂等重放标记：`true` 表示返回首次幂等结果（契约 §1.8）。
  static const String idempotencyReplayed = 'Idempotency-Replayed';

  /// 资料更新的乐观并发版本头（`PATCH /v1/users/me/profile`）。
  static const String ifMatch = 'If-Match';

  /// 附件单 Range 下载头（`GET /v1/host/attachments/{attachmentId}`）。
  static const String range = 'Range';

  /// 控制平面在 `GET /v1/attachments/{attachmentId}` 响应中下发的短期删除令牌，
  /// 仅上传者或服务器管理员（owner/admin）会收到；通过 `Authorization: Bearer`
  /// 提交给主机数据面的 `DELETE /v1/host/attachments/{attachmentId}`。
  /// 该头由本仓库 Worker 与主机约定（冻结契约未规定令牌线格式）。
  static const String attachmentDeleteToken = 'X-Attachment-Delete-Token';
}

/// 规范错误码（docs/contracts/error-codes.json，23 个）。
abstract final class ContractErrorCodes {
  static const String badRequest = 'bad_request';
  static const String validationError = 'validation_error';
  static const String unsupportedVersion = 'unsupported_version';
  static const String unauthorized = 'unauthorized';
  static const String forbidden = 'forbidden';
  static const String notFound = 'not_found';
  static const String methodNotAllowed = 'method_not_allowed';
  static const String conflict = 'conflict';
  static const String idempotencyConflict = 'idempotency_conflict';
  static const String preconditionFailed = 'precondition_failed';
  static const String payloadTooLarge = 'payload_too_large';
  static const String quotaExceeded = 'quota_exceeded';
  static const String unsupportedMediaType = 'unsupported_media_type';
  static const String rangeNotSatisfiable = 'range_not_satisfiable';
  static const String expired = 'expired';
  static const String replayRejected = 'replay_rejected';
  static const String requestTimeout = 'request_timeout';
  static const String rateLimited = 'rate_limited';
  static const String unknownAction = 'unknown_action';
  static const String handlerError = 'handler_error';
  static const String internalError = 'internal_error';
  static const String serviceUnavailable = 'service_unavailable';
  static const String gatewayTimeout = 'gateway_timeout';

  /// 客户端本地错误码（不属于服务端契约枚举）：网络不可达、响应格式非法、
  /// 本地数据源 I/O 失败。
  static const String networkError = 'network_error';
  static const String invalidResponse = 'invalid_response';
  static const String ioError = 'io_error';

  static const Set<String> all = <String>{
    badRequest,
    validationError,
    unsupportedVersion,
    unauthorized,
    forbidden,
    notFound,
    methodNotAllowed,
    conflict,
    idempotencyConflict,
    preconditionFailed,
    payloadTooLarge,
    quotaExceeded,
    unsupportedMediaType,
    rangeNotSatisfiable,
    expired,
    replayRejected,
    requestTimeout,
    rateLimited,
    unknownAction,
    handlerError,
    internalError,
    serviceUnavailable,
    gatewayTimeout,
  };

  static bool isKnown(String code) => all.contains(code);
}

final RegExp _uuidV7 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final RegExp _rfc3339Utc = RegExp(
  r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$',
);
final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');
final RegExp _mimeType = RegExp(r'^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$');
final RegExp _httpsUrl = RegExp(r'^https://[^\s]+$');
final RegExp _wssUrl = RegExp(r'^wss://[^\s]+$');

bool isUuidV7(String value) => _uuidV7.hasMatch(value);
bool isRfc3339Utc(String value) => _rfc3339Utc.hasMatch(value);
bool isSha256Hex(String value) => _sha256Hex.hasMatch(value);
bool isMimeType(String value) => _mimeType.hasMatch(value);
bool isHttpsUrl(String value) => _httpsUrl.hasMatch(value);
bool isWssUrl(String value) => _wssUrl.hasMatch(value);

/// 将契约要求的 UTC 时间格式化为 RFC3339（小数秒按需，始终以 Z 结尾）。
String formatRfc3339Utc(DateTime value) {
  final DateTime utc = value.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  final String base = '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-'
      '${two(utc.day)}T${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}';
  if (utc.millisecond == 0 && utc.microsecond == 0) {
    return '${base}Z';
  }
  final int micros = utc.millisecond * 1000 + utc.microsecond;
  final String fraction = micros.toString().padLeft(6, '0').replaceFirst(RegExp(r'0+$'), '');
  return '$base.${fraction}Z';
}

/// 校验并解析 UTC 时间字符串；格式非法返回 null。
DateTime? tryParseRfc3339Utc(String value) {
  if (!isRfc3339Utc(value)) {
    return null;
  }
  final DateTime? parsed = DateTime.tryParse(value);
  if (parsed == null) {
    return null;
  }
  return parsed.toUtc();
}
