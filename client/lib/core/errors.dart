/// 脱敏：移除形如密钥、令牌、密码、会话、Cookie、凭据的片段。
///
/// 所有进入日志、诊断信息或 UI 的字符串都必须先经过本函数。
/// 注意：脱敏是纵深防御，不能替代「不采集/不传递密钥」的设计约束。
String redactSensitive(String input) {
  var output = input.replaceAllMapped(
    RegExp(
      r'\bbearer\s+[A-Za-z0-9._~+/=-]+',
      caseSensitive: false,
    ),
    (_) => 'Bearer [REDACTED]',
  );
  output = output.replaceAllMapped(
    RegExp(
      r'''\b(authorization|bearer|token|secret|password|passwd|api[_-]?key|session|cookie|dpapi|credential|private[_-]?key)\b(\s*[:=]\s*)(\[REDACTED\]|"[^"]*"|'[^']*'|[^\s,;&}\]]+)''',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}${match.group(2)}[REDACTED]',
  );
  return output;
}

/// 脱敏后的应用错误基类。
///
/// [cause] 仅用于进程内诊断，禁止直接写入日志或展示给用户；
/// 请使用 [safeMessage] 或 [SafeLog] 输出。
class AppError implements Exception {
  const AppError({
    required this.code,
    required this.message,
    this.cause,
  });

  /// 稳定的机器可读错误码，例如 bad_request / forbidden / unexpected_error。
  final String code;

  /// 可展示给用户的脱敏描述。
  final String message;

  /// 原始异常，仅用于内部诊断，绝不参与日志输出。
  final Object? cause;

  /// 日志与 UI 唯一安全入口：不包含 [cause]。
  String get safeMessage => redactSensitive(message);

  /// 将未知异常转换为脱敏的 AppError，避免原始异常字符串泄露凭据。
  static AppError fromUnknown(
    Object error, {
    String code = 'unexpected_error',
    String message = '发生未知错误，请稍后重试',
  }) {
    if (error is AppError) {
      return error;
    }
    return AppError(code: code, message: message);
  }

  @override
  String toString() => '$code: $safeMessage';
}

/// 脱敏后的 API 调用失败模型。
class ApiFailure extends AppError {
  const ApiFailure({
    required super.code,
    required super.message,
    this.statusCode,
    this.details = const <String, Object?>{},
    this.requestId,
    this.retryAfterSeconds,
    super.cause,
  });

  /// HTTP 状态码（仅适用于 HTTP 传输；本机 IPC 为 null）。
  final int? statusCode;

  /// 契约错误信封中的脱敏 `details`（`docs/API_CONTRACT.md §1.6`）；无则空。
  final Map<String, Object?> details;

  /// 服务端请求关联 ID（来自错误信封或 `X-Request-Id` 响应头）。
  final String? requestId;

  /// 429 响应 `Retry-After` 秒数（非 429 或缺失时为 null）。
  final int? retryAfterSeconds;

  /// 通用 HTTP 状态码到脱敏错误码的映射，不假定任何 B-01 专属错误格式。
  static ApiFailure fromHttpStatus(
    int statusCode, {
    String? message,
    Object? cause,
  }) {
    final String code;
    final String fallback;
    if (statusCode >= 200 && statusCode < 300) {
      throw ArgumentError.value(statusCode, 'statusCode', 'not a failure status');
    } else if (statusCode == 400) {
      code = 'bad_request';
      fallback = '请求格式有误';
    } else if (statusCode == 401) {
      code = 'unauthorized';
      fallback = '需要重新登录';
    } else if (statusCode == 403) {
      code = 'forbidden';
      fallback = '没有执行此操作的权限';
    } else if (statusCode == 404) {
      code = 'not_found';
      fallback = '请求的资源不存在';
    } else if (statusCode == 429) {
      code = 'rate_limited';
      fallback = '请求过于频繁，请稍后重试';
    } else if (statusCode >= 500) {
      code = 'server_error';
      fallback = '服务暂时不可用';
    } else {
      code = 'http_error';
      fallback = '请求失败';
    }
    return ApiFailure(
      code: code,
      message: redactSensitive(message ?? fallback),
      statusCode: statusCode,
      cause: cause,
    );
  }

  /// 从脱敏后的 JSON 失败响应构造；不存在时返回 null。
  static ApiFailure? tryFromJson(Object? raw) {
    if (raw is! Map<String, Object?>) {
      return null;
    }
    final Object? code = raw['code'];
    final Object? message = raw['message'];
    if (code is! String || code.isEmpty) {
      return null;
    }
    final Object? status = raw['status_code'] ?? raw['status'];
    return ApiFailure(
      code: code,
      message: redactSensitive(message is String && message.isNotEmpty
          ? message
          : '请求失败'),
      statusCode: status is int ? status : null,
    );
  }
}
