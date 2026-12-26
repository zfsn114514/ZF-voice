/// 聊天附件本地拦截策略（spec FR-08 / AC-15 / B-4）。
///
/// 单文件 ≤ 8 MiB，超限在客户端本地直接拒绝，不发起上传。
library;

import '../../core/config.dart';

abstract final class AttachmentPolicy {
  /// 附件大小上限（字节）。
  static int get maxBytes => AppConfig.maxAttachmentBytes;

  static bool withinLimit(int bytes) => bytes >= 0 && bytes <= maxBytes;

  /// 返回可读的超限文案；未超限时返回 null。
  static String? rejectionReason(int bytes) {
    if (bytes < 0) return '无法读取文件大小';
    if (bytes > maxBytes) {
      return '附件超过 8 MB 上限（当前 ${(bytes / 1024 / 1024).toStringAsFixed(1)} MB），无法发送';
    }
    return null;
  }
}
