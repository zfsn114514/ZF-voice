import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/time_format.dart';

void main() {
  group('time_format', () {
    test('时钟格式补零到两位并转本地时区', () {
      final DateTime time = DateTime.utc(2026, 1, 2, 3, 4);
      final DateTime local = time.toLocal();
      final String expected = '${local.hour.toString().padLeft(2, '0')}:'
          '${local.minute.toString().padLeft(2, '0')}';
      expect(formatClock(time), expected);
    });

    test('完整时间包含日期与时钟', () {
      final DateTime time = DateTime(2026, 12, 26, 9, 5);
      expect(formatDateTime(time), '2026-12-26 09:05');
    });

    test('相对时间区分刚刚、分钟、当天与更早', () {
      final DateTime now = DateTime(2026, 12, 26, 12, 0);
      expect(formatRelative(now, now: now), '刚刚');
      expect(
        formatRelative(now.subtract(const Duration(minutes: 30)), now: now),
        '30 分钟前',
      );
      expect(
        formatRelative(now.subtract(const Duration(hours: 2)), now: now),
        '10:00',
      );
      expect(
        formatRelative(DateTime(2026, 12, 24, 8, 30), now: now),
        '2026-12-24 08:30',
      );
    });
  });
}