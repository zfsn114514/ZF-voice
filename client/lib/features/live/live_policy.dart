/// 直播策略（spec 2.9 / FR-10 / AC-19）：观众软上限 20、推流规格、心跳与标题校验。
library;

import '../../core/config.dart';

/// 一档可选推流编码规格（主播开播时选择）。
class LiveQuality {
  const LiveQuality({
    required this.key,
    required this.label,
    required this.width,
    required this.height,
    required this.fps,
    required this.videoBitrate,
    required this.audioBitrate,
  });

  /// 规格标识（与本地选择一致，不上传服务端）。
  final String key;
  final String label;
  final int width;
  final int height;
  final int fps;
  final int videoBitrate;
  final int audioBitrate;
}

abstract final class LivePolicy {
  /// 单场观众软上限；到达后客户端给出提示，不强制踢人。
  static int get viewerSoftLimit => AppConfig.liveViewerSoftLimit;

  static bool isAtLimit(int currentViewers) => currentViewers >= viewerSoftLimit;

  /// 到达软上限时返回提示文案；未到达返回 null。
  static String? viewerLimitHint(int currentViewers) {
    if (!isAtLimit(currentViewers)) return null;
    return '当前直播间观众已达 $viewerSoftLimit 人上限，新观众可能进入不畅';
  }

  /// 429 观众超限服务端文案（原样呈现，不重试）。
  static String get viewerLimitMessage =>
      '本场直播观众已达上限（$viewerSoftLimit 人）';

  /// 标题长度上限（与站点 `validateDisplayName` 一致：1~24 字符，不含 `<>`）。
  static const int titleMaxLength = 24;

  /// 心跳间隔：30 秒一次。
  static const Duration heartbeatInterval = Duration(seconds: 30);

  /// 心跳连续失败次数阈值：约 90 秒（3 × 30s）后自动结束直播。
  static const int maxHeartbeatFailures = 3;

  /// 默认推流规格（spec 2.9）。
  static const int defaultWidth = 1280;
  static const int defaultHeight = 720;
  static const int defaultFps = 30;
  static const int defaultVideoBitrate = 2500 * 1000; // 2500 kbps
  static const int defaultAudioBitrate = 64 * 1000; // Opus 64 kbps

  /// 桌面端是否支持「共享系统音频（WASAPI loopback / display audio）」。
  ///
  /// 实测依据（本仓库固定 flutter_webrtc 0.12.12+hotfix.1）：原生 `GetDisplayMedia`
  /// （`common/cpp/src/flutter_screen_capture.cc`）对桌面采集只组装视频轨，
  /// `params["audioTracks"]` 被硬编码为空列表，不读取 `audio` 约束，也未实现 loopback
  /// 采集；诊断工具探针（`ZF_PROBE_DISPLAY_AUDIO=1`，audio 取 `loopback`/`true`/
  /// 约束 Map 三种写法）均只拿到 1 条视频轨、0 条音频轨。
  /// upstream flutter_webrtc 1.8.0 已新增 WASAPI loopback 采集，但当前
  /// livekit_client 2.3.3 约束 `flutter_webrtc ^0.12.5`，要启用须整体升级到
  /// livekit_client 2.16.x（换成 livekit_ffi native assets 内核），属独立升级任务。
  /// 因此桌面端不暴露可勾选的「共享系统音频」开关，界面置灰并写明原因，不假装支持。
  /// Android 侧 MediaProjection 的音频采集能力不在本常量覆盖范围内。
  static const bool systemAudioSupported = false;

  /// 系统音频不可用时展示给用户的说明文案。
  static const String systemAudioUnsupportedReason =
      '当前桌面环境不支持采集系统音频：屏幕共享仅含画面，声音来自麦克风';

  /// 可选编码档位：默认 720p30/2500k，高清 1080p30/4000k。
  static const List<LiveQuality> qualities = <LiveQuality>[
    LiveQuality(
      key: '720p30',
      label: '720p · 30fps · 2500kbps',
      width: 1280,
      height: 720,
      fps: 30,
      videoBitrate: 2500 * 1000,
      audioBitrate: 64 * 1000,
    ),
    LiveQuality(
      key: '1080p30',
      label: '1080p · 30fps · 4000kbps',
      width: 1920,
      height: 1080,
      fps: 30,
      videoBitrate: 4000 * 1000,
      audioBitrate: 64 * 1000,
    ),
  ];

  /// 默认档位（720p30/2500k）。
  static LiveQuality get defaultQuality => qualities.first;

  /// 校验开播标题；返回中文原因，null 表示通过。
  static String? validateTitle(String? raw) {
    final String title = (raw ?? '').trim();
    if (title.isEmpty) return '请填写直播标题';
    if (title.length > titleMaxLength) return '标题不能超过 $titleMaxLength 个字符';
    if (title.contains('<') || title.contains('>')) return '标题不能包含 < 或 >';
    return null;
  }

  /// 广场列表排序：直播中优先，其余按开始时间新到旧。
  static int compareByLiveFirst(LiveStreamSortable a, LiveStreamSortable b) {
    if (a.isLive != b.isLive) return a.isLive ? -1 : 1;
    return b.startedAt.compareTo(a.startedAt);
  }
}

/// 参与「直播中优先」排序所需的最小字段视图。
abstract class LiveStreamSortable {
  bool get isLive;
  int get startedAt;
}
