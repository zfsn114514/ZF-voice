/// 直播策略（spec 2.9 / FR-10 / AC-19）：观众软上限 20、默认推流规格。
library;

import '../../core/config.dart';

abstract final class LivePolicy {
  /// 单场观众软上限；到达后客户端给出提示，不强制踢人。
  static int get viewerSoftLimit => AppConfig.liveViewerSoftLimit;

  static bool isAtLimit(int currentViewers) => currentViewers >= viewerSoftLimit;

  /// 到达软上限时返回提示文案；未到达返回 null。
  static String? viewerLimitHint(int currentViewers) {
    if (!isAtLimit(currentViewers)) return null;
    return '当前直播间观众已达 $viewerSoftLimit 人上限，新观众可能进入不畅';
  }

  /// 默认推流规格（spec 2.9）。
  static const int defaultWidth = 1280;
  static const int defaultHeight = 720;
  static const int defaultFps = 30;
  static const int defaultVideoBitrate = 2500 * 1000; // 2500 kbps
  static const int defaultAudioBitrate = 64 * 1000; // Opus 64 kbps
}
