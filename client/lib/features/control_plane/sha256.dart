/// 纯 Dart SHA-256（FIPS 180-4），零第三方依赖。
///
/// 用于计算附件整体与分块的 `sha256Hex`（契约要求 64 位小写十六进制），
/// 支持分块增量更新，避免把 5 GB 文件整体读入内存。
library;

import 'dart:typed_data';

const List<int> _k = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

const List<int> _initialHash = <int>[
  0x6a09e667,
  0xbb67ae85,
  0x3c6ef372,
  0xa54ff53a,
  0x510e527f,
  0x9b05688c,
  0x1f83d9ab,
  0x5be0cd19,
];

const String _hexDigits = '0123456789abcdef';

/// 增量 SHA-256 计算器。
class Sha256 {
  Sha256._();

  factory Sha256.start() => Sha256._();

  final List<int> _h = List<int>.from(_initialHash);
  final Uint8List _buffer = Uint8List(64);
  int _bufferLength = 0;
  int _totalBytes = 0;
  bool _closed = false;

  /// 追加任意长度数据（可在关闭前多次调用）。
  void add(List<int> data) {
    if (_closed) {
      throw StateError('Sha256 已完成，不能继续追加数据');
    }
    _totalBytes += data.length;
    int offset = 0;
    if (_bufferLength > 0) {
      final int need = 64 - _bufferLength;
      if (data.length < need) {
        _buffer.setRange(_bufferLength, _bufferLength + data.length, data);
        _bufferLength += data.length;
        return;
      }
      _buffer.setRange(_bufferLength, 64, data);
      offset = need;
      _processBlock(_buffer, 0);
      _bufferLength = 0;
    }
    while (offset + 64 <= data.length) {
      _processBlock(data, offset);
      offset += 64;
    }
    final int remaining = data.length - offset;
    if (remaining > 0) {
      _buffer.setRange(0, remaining, data, offset);
      _bufferLength = remaining;
    }
  }

  /// 填充并输出 32 字节摘要；只能调用一次。
  Uint8List close() {
    if (_closed) {
      throw StateError('Sha256 已完成，不能重复关闭');
    }
    _closed = true;

    final int bitLengthHigh = _totalBytes ~/ 0x20000000;
    final int bitLengthLow = (_totalBytes * 8) & 0xffffffff;

    _buffer[_bufferLength] = 0x80;
    _bufferLength += 1;
    if (_bufferLength > 56) {
      _buffer.fillRange(_bufferLength, 64, 0);
      _processBlock(_buffer, 0);
      _bufferLength = 0;
    }
    _buffer.fillRange(_bufferLength, 56, 0);
    _buffer[56] = (bitLengthHigh >>> 24) & 0xff;
    _buffer[57] = (bitLengthHigh >>> 16) & 0xff;
    _buffer[58] = (bitLengthHigh >>> 8) & 0xff;
    _buffer[59] = bitLengthHigh & 0xff;
    _buffer[60] = (bitLengthLow >>> 24) & 0xff;
    _buffer[61] = (bitLengthLow >>> 16) & 0xff;
    _buffer[62] = (bitLengthLow >>> 8) & 0xff;
    _buffer[63] = bitLengthLow & 0xff;
    _processBlock(_buffer, 0);

    final Uint8List digest = Uint8List(32);
    for (int i = 0; i < 8; i += 1) {
      final int word = _h[i];
      digest[i * 4] = (word >>> 24) & 0xff;
      digest[i * 4 + 1] = (word >>> 16) & 0xff;
      digest[i * 4 + 2] = (word >>> 8) & 0xff;
      digest[i * 4 + 3] = word & 0xff;
    }
    return digest;
  }

  /// 输出 64 位小写十六进制摘要。
  String closeHex() => _hexOf(close());

  void _processBlock(List<int> block, int offset) {
    final Uint32List w = Uint32List(64);
    for (int i = 0; i < 16; i += 1) {
      final int j = offset + i * 4;
      w[i] = ((block[j] & 0xff) << 24) |
          ((block[j + 1] & 0xff) << 16) |
          ((block[j + 2] & 0xff) << 8) |
          (block[j + 3] & 0xff);
    }
    for (int i = 16; i < 64; i += 1) {
      final int x = w[i - 15];
      final int y = w[i - 2];
      final int s0 = _rotr(x, 7) ^ _rotr(x, 18) ^ (x >>> 3);
      final int s1 = _rotr(y, 17) ^ _rotr(y, 19) ^ (y >>> 10);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }

    int a = _h[0];
    int b = _h[1];
    int c = _h[2];
    int d = _h[3];
    int e = _h[4];
    int f = _h[5];
    int g = _h[6];
    int h = _h[7];

    for (int i = 0; i < 64; i += 1) {
      final int s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final int ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final int temp1 = (h + s1 + ch + _k[i] + w[i]) & 0xffffffff;
      final int s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final int maj = (a & b) ^ (a & c) ^ (b & c);
      final int temp2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }

    _h[0] = (_h[0] + a) & 0xffffffff;
    _h[1] = (_h[1] + b) & 0xffffffff;
    _h[2] = (_h[2] + c) & 0xffffffff;
    _h[3] = (_h[3] + d) & 0xffffffff;
    _h[4] = (_h[4] + e) & 0xffffffff;
    _h[5] = (_h[5] + f) & 0xffffffff;
    _h[6] = (_h[6] + g) & 0xffffffff;
    _h[7] = (_h[7] + h) & 0xffffffff;
  }

  static int _rotr(int value, int shift) =>
      ((value >>> shift) | (value << (32 - shift))) & 0xffffffff;

  static String _hexOf(Uint8List bytes) {
    final StringBuffer buffer = StringBuffer();
    for (final int byte in bytes) {
      buffer.write(_hexDigits[(byte >>> 4) & 0x0f]);
      buffer.write(_hexDigits[byte & 0x0f]);
    }
    return buffer.toString();
  }
}

/// 计算一段字节的 SHA-256 十六进制摘要。
String sha256Hex(List<int> data) {
  final Sha256 hasher = Sha256.start();
  hasher.add(data);
  return hasher.closeHex();
}

/// 流式计算字节流的 SHA-256 十六进制摘要（不整体载入内存）。
Future<String> sha256HexOfStream(Stream<List<int>> stream) async {
  final Sha256 hasher = Sha256.start();
  await for (final List<int> chunk in stream) {
    hasher.add(chunk);
  }
  return hasher.closeHex();
}
