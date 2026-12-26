/// 头像本地处理（spec FR-11 / AC-21 / AC-22）：
/// 本地选图 → 居中裁方形 → 缩放到 256×256 → 编码；不提供 URL 输入。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../core/config.dart';

class AvatarProcessResult {
  const AvatarProcessResult({required this.bytes, required this.mime});
  final Uint8List bytes;
  final String mime;
}

class AvatarProcessException implements Exception {
  AvatarProcessException(this.message);
  final String message;
  @override
  String toString() => message;
}

abstract final class AvatarProcessor {
  /// 解码并裁切为 256×256 方形头像。
  ///
  /// [source] 原图字节；支持 JPEG / PNG / WebP。
  static AvatarProcessResult process(Uint8List source) {
    if (source.lengthInBytes > AppConfig.maxAvatarSourceBytes) {
      throw AvatarProcessException('原图超过 2 MB，请选择更小的图片');
    }
    final img.Image? decoded = img.decodeImage(source);
    if (decoded == null) {
      throw AvatarProcessException('无法识别的图片格式');
    }

    final int side = decoded.width < decoded.height ? decoded.width : decoded.height;
    final int left = ((decoded.width - side) / 2).floor();
    final int top = ((decoded.height - side) / 2).floor();
    final img.Image square = img.copyCrop(
      decoded,
      x: left,
      y: top,
      width: side,
      height: side,
    );
    final img.Image resized = img.copyResize(
      square,
      width: AppConfig.avatarTargetSize,
      height: AppConfig.avatarTargetSize,
      interpolation: img.Interpolation.average,
    );

    final Uint8List bytes = img.encodePng(resized);
    return AvatarProcessResult(bytes: bytes, mime: 'image/png');
  }

  /// 编码为 dataURL（站点 `PATCH /api/voice/me {avatar: dataURL}` 契约）。
  static String toDataUrl(AvatarProcessResult result) =>
      'data:${result.mime};base64,${base64Encode(result.bytes)}';

  /// 校验图片魔数（不信任扩展名）。
  static bool hasSupportedMagicBytes(Uint8List bytes) {    if (bytes.length < 12) return false;
    // JPEG
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true;
    // PNG
    if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
      return true;
    }
    // WebP: RIFF .... WEBP
    if (bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
        bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) {
      return true;
    }
    return false;
  }
}
