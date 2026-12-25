import 'package:flutter/foundation.dart';

import 'package:zfvoice_client/core/errors.dart';

/// 安全日志出口：输出前统一脱敏，且绝不输出 [AppError.cause] 或原始异常文本。
abstract final class SafeLog {
  /// 构造一条可安全写入日志的单行文本（供测试与结构化日志使用）。
  static String format(String tag, Object error) {
    final String code;
    final String message;
    if (error is AppError) {
      code = error.code;
      message = error.safeMessage;
    } else {
      code = 'unexpected_error';
      message = '诊断信息已脱敏';
    }
    final String cleanTag = redactSensitive(tag).replaceAll(RegExp(r'\s+'), ' ');
    final String cleanMessage =
        redactSensitive(message).replaceAll(RegExp(r'\s+'), ' ');
    return '[$cleanTag] $code: $cleanMessage';
  }

  /// 输出脱敏后的错误日志。
  static void error(String tag, Object failure) {
    debugPrint(format(tag, failure));
  }
}
