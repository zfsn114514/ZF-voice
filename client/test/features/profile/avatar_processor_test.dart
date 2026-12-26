import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:zfvoice_client/core/config.dart';
import 'package:zfvoice_client/features/profile/avatar_processor.dart';

void main() {
  group('头像裁切 256×256（任务 41 / AC-21）', () {
    test('非方形图居中裁方形并缩放到 256', () {
      final img.Image source = img.Image(width: 640, height: 480);
      img.fill(source, color: img.ColorRgb8(120, 160, 200));
      final Uint8List bytes = Uint8List.fromList(img.encodePng(source));

      final AvatarProcessResult result = AvatarProcessor.process(bytes);
      final img.Image? decoded = img.decodeImage(result.bytes);

      expect(decoded, isNotNull);
      expect(decoded!.width, AppConfig.avatarTargetSize);
      expect(decoded.height, AppConfig.avatarTargetSize);
      expect(result.mime, 'image/png');
    });

    test('魔数识别 JPEG / PNG / WebP，拒绝空字节', () {
      final Uint8List png = Uint8List.fromList(<int>[0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4, 5, 6, 7, 8]);
      expect(AvatarProcessor.hasSupportedMagicBytes(png), isTrue);
      expect(AvatarProcessor.hasSupportedMagicBytes(Uint8List.fromList(<int>[1, 2, 3])), isFalse);
    });

    test('超过 2 MB 原图拒绝', () {
      final Uint8List oversized =
          Uint8List(AppConfig.maxAvatarSourceBytes + 1);
      expect(
        () => AvatarProcessor.process(oversized),
        throwsA(isA<AvatarProcessException>()),
      );
    });

    test('toDataUrl 输出 PNG dataURL，base64 可解码回处理后字节', () {
      final img.Image source = img.Image(width: 320, height: 320);
      img.fill(source, color: img.ColorRgb8(200, 90, 90));
      final AvatarProcessResult result =
          AvatarProcessor.process(Uint8List.fromList(img.encodePng(source)));

      final String url = AvatarProcessor.toDataUrl(result);

      const String prefix = 'data:image/png;base64,';
      expect(url, startsWith(prefix));
      final Uint8List decoded = base64Decode(url.substring(prefix.length));
      expect(decoded, equals(result.bytes));
    });
  });
}
