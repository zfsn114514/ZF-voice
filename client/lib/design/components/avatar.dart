/// 头像组件：在线环 / 直播环（spec 2.6.2）。
library;

import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../theme.dart';
import '../tokens.dart';

enum ZFPresence { online, away, offline, live }

class ZFAvatar extends StatelessWidget {
  const ZFAvatar({
    super.key,
    this.bytes,
    this.name = '',
    this.presence,
    this.radius = 20,
  });

  /// 已解码的头像字节（本地解码后展示）；为空时显示首字占位。
  final Uint8List? bytes;
  final String name;
  final ZFPresence? presence;
  final double radius;

  Color? get _ringColor {
    switch (presence) {
      case ZFPresence.online:
        return ZFColors.online;
      case ZFPresence.away:
        return ZFColors.away;
      case ZFPresence.live:
        return ZFColors.live;
      case ZFPresence.offline:
      case null:
        return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final String initial = name.trim().isNotEmpty ? name.trim().characters.first : '?';
    final ImageProvider? image =
        bytes != null ? MemoryImage(bytes!) : null;

    return Stack(
      alignment: Alignment.bottomRight,
      children: <Widget>[
        Container(
          width: radius * 2,
          height: radius * 2,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: p.overlay,
            border: _ringColor != null
                ? Border.all(color: _ringColor!, width: 2)
                : null,
            image: image != null ? DecorationImage(image: image, fit: BoxFit.cover) : null,
          ),
          alignment: Alignment.center,
          child: image == null
              ? Text(
                  initial,
                  style: TextStyle(
                    color: p.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: radius * 0.8,
                  ),
                )
              : null,
        ),
        if (presence == ZFPresence.live)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: ZFColors.live,
              borderRadius: BorderRadius.circular(4),
            ),
            child: const Text(
              '直播',
              style: TextStyle(color: Colors.white, fontSize: 9, fontWeight: FontWeight.w600),
            ),
          ),
      ],
    );
  }
}
