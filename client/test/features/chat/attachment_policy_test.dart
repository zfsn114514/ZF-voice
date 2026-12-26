import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/config.dart';
import 'package:zfvoice_client/features/chat/attachment_policy.dart';

void main() {
  group('附件 8 MB 本地拦截（任务 32 / AC-15）', () {
    test('8 MB 以内放行，超限拒绝且不发起上传', () {
      expect(AttachmentPolicy.withinLimit(8 * 1024 * 1024), isTrue);
      expect(AttachmentPolicy.withinLimit(8 * 1024 * 1024 + 1), isFalse);
      expect(AttachmentPolicy.rejectionReason(AppConfig.maxAttachmentBytes), isNull);
      final String? reason =
          AttachmentPolicy.rejectionReason(9 * 1024 * 1024);
      expect(reason, isNotNull);
      expect(reason, contains('8 MB'));
    });

    test('负大小视为不可读', () {
      expect(AttachmentPolicy.withinLimit(-1), isFalse);
      expect(AttachmentPolicy.rejectionReason(-1), contains('无法读取'));
    });
  });
}
