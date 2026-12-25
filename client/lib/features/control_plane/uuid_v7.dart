/// RFC 9562 UUIDv7 生成器（客户端本地生成资源 ID 与幂等键）。
library;

import 'dart:math';

const String _hexDigits = '0123456789abcdef';

/// 生成小写连字符 UUIDv7。
///
/// 48 位毫秒时间戳 + 版本位 7 + 变体位 10 + 74 位安全随机数。
/// [now] 与 [random] 仅用于测试确定性；生产调用不传参数。
String generateUuidV7({DateTime? now, Random? random}) {
  final int millis = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
  final Random rng = random ?? Random.secure();
  final List<int> bytes = List<int>.filled(16, 0);
  bytes[0] = (millis >> 40) & 0xff;
  bytes[1] = (millis >> 32) & 0xff;
  bytes[2] = (millis >> 24) & 0xff;
  bytes[3] = (millis >> 16) & 0xff;
  bytes[4] = (millis >> 8) & 0xff;
  bytes[5] = millis & 0xff;
  for (int i = 6; i < 16; i += 1) {
    bytes[i] = rng.nextInt(256);
  }
  // version 7 in the high nibble of byte 6; RFC 9562 variant 10 in byte 8.
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;

  final StringBuffer out = StringBuffer();
  for (int i = 0; i < 16; i += 1) {
    if (i == 4 || i == 6 || i == 8 || i == 10) {
      out.write('-');
    }
    out.write(_hexDigits[(bytes[i] >> 4) & 0x0f]);
    out.write(_hexDigits[bytes[i] & 0x0f]);
  }
  return out.toString();
}
