/// 视图状态与错误展示文案。
library;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';

/// 统一的异步视图状态。
enum ViewStatus {
  idle,
  loading,
  ready,
  empty,
  error,
  unauthorized,
  rateLimited;

  bool get isBusy => this == ViewStatus.loading;

  bool get isFailure =>
      this == ViewStatus.error ||
      this == ViewStatus.unauthorized ||
      this == ViewStatus.rateLimited;
}

/// 判断错误是否表示会话失效（需要回到登录页）。
bool isSessionExpired(AppError error) =>
    error.code == ContractErrorCodes.unauthorized ||
    error.code == ContractErrorCodes.expired;

/// 把脱敏错误转换为可展示的多行文案：消息 + 请求 ID + 限流重试秒数。
///
/// 永不包含令牌：`ApiFailure.message` 与 `details` 在契约层已脱敏截断，
/// 这里再经 [AppError.safeMessage] 兜底。
String describeError(AppError error) {
  final StringBuffer buffer = StringBuffer(error.safeMessage);
  if (error is ApiFailure) {
    final String? requestId = error.requestId;
    if (requestId != null && requestId.isNotEmpty) {
      buffer.write('\n请求 ID：$requestId');
    }
    final int? retryAfter = error.retryAfterSeconds;
    if (error.code == ContractErrorCodes.rateLimited && retryAfter != null) {
      buffer.write('\n请在 $retryAfter 秒后重试');
    }
  }
  return buffer.toString();
}
