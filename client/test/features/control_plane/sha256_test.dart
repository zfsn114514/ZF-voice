import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';

void main() {
  group('SHA-256 测试向量', () {
    test('FIPS 180-4 标准向量', () {
      expect(
        sha256Hex(const <int>[]),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256Hex('abc'.codeUnits),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256Hex('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'.codeUnits),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
    });

    test('百万个 a 向量（多块增量处理）', () async {
      const String expected = 'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0';
      final Sha256 hasher = Sha256.start();
      final List<int> block = List<int>.filled(1000, 0x61);
      for (int i = 0; i < 1000; i += 1) {
        hasher.add(block);
      }
      expect(hasher.closeHex(), expected);

      final String streamed = await sha256HexOfStream(
        Stream<List<int>>.fromIterable(
          List<List<int>>.generate(1000, (_) => block),
        ),
      );
      expect(streamed, expected);
    });

    test('任意分片边界与一次性计算结果一致', () {
      final List<int> data = List<int>.generate(200, (int i) => (i * 37) & 0xff);
      final String oneShot = sha256Hex(data);
      for (final int step in <int>[1, 7, 63, 64, 65, 128]) {
        final Sha256 hasher = Sha256.start();
        for (int offset = 0; offset < data.length; offset += step) {
          final int end = offset + step > data.length ? data.length : offset + step;
          hasher.add(data.sublist(offset, end));
        }
        expect(hasher.closeHex(), oneShot, reason: 'step=$step');
      }
    });

    test('关闭后不可复用或重复关闭', () {
      final Sha256 hasher = Sha256.start();
      hasher.add(const <int>[1, 2, 3]);
      hasher.close();
      expect(hasher.close, throwsStateError);
      expect(() => hasher.add(const <int>[4]), throwsStateError);
    });
  });
}
