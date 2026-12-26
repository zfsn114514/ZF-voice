import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/byte_format.dart';

void main() {
  group('byte_format', () {
    test('字节数按 1024 进制换算', () {
      expect(formatBytes(0), '0 B');
      expect(formatBytes(-5), '0 B');
      expect(formatBytes(999), '999 B');
      expect(formatBytes(1024), '1.0 KB');
      expect(formatBytes(1536), '1.5 KB');
      expect(formatBytes(5 * 1024 * 1024), '5.0 MB');
      expect(formatBytes(3 * 1024 * 1024 * 1024), '3.0 GB');
    });

    test('速率与剩余时间文案', () {
      expect(formatRate(0), '0 B/s');
      expect(formatRate(1536), '1.5 KB/s');
      expect(formatEta(const Duration(seconds: 0)), '即将完成');
      expect(formatEta(const Duration(seconds: 42)), '剩余 42 秒');
      expect(formatEta(const Duration(seconds: 130)), '剩余 2 分 10 秒');
      expect(formatEta(const Duration(hours: 1, minutes: 5)), '剩余 1 小时 5 分');
    });
  });
}