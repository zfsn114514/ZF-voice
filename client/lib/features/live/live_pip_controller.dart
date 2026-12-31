/// 直播小窗（PiP）控制器：与路由解耦的会话持有方。
///
/// 观看页把正在订阅的 [LiveWatchSession] 交给本控制器后，页面可以出栈；
/// 小窗由应用根层的 Overlay 常驻渲染，切换到频道 / 聊天 / 设置等路由时不被销毁。
/// 控制器只负责持有会话、位置与状态，不直接碰 UI；界面见 [LivePipOverlay]。
library;

import 'package:material_ui/material_ui.dart';

import 'live_api.dart';
import 'live_media_session.dart';

/// 还原时交回观看页的快照（会话 + 列表项 + 已取到的订阅凭证）。
class LivePipSnapshot {
  const LivePipSnapshot({
    required this.session,
    required this.stream,
    this.credentials,
  });

  final LiveWatchSession session;
  final LiveStreamSummary stream;
  final LiveCredentials? credentials;
}

class LivePipController extends ChangeNotifier {
  /// 小窗固定尺寸（宽 × 高）。
  static const Size miniSize = Size(320, 180);

  LiveWatchSession? _session;
  LiveStreamSummary? _stream;
  LiveCredentials? _credentials;
  String? _title;
  Offset _position = const Offset(16, 96);
  bool _visible = false;

  LiveWatchSession? get session => _session;
  LiveStreamSummary? get stream => _stream;
  LiveCredentials? get credentials => _credentials;
  String? get title => _title;
  bool get visible => _visible;
  Offset get position => _position;

  /// 会话是否已被小窗接管（观看页据此跳过 dispose）。
  bool get ownsSession => _session != null;

  /// 进入小窗：接管 [session] 与对应直播信息。
  void enter({
    required LiveWatchSession session,
    required LiveStreamSummary stream,
    LiveCredentials? credentials,
  }) {
    _session = session;
    _stream = stream;
    _credentials = credentials;
    _title = stream.title.isEmpty ? '直播' : stream.title;
    _visible = true;
    notifyListeners();
  }

  /// 还原回正常观看页：取出快照并隐藏小窗，控制器不再持有会话。
  /// 返回 null 表示当前没有可还原的小窗。
  LivePipSnapshot? takeForRestore() {
    final LiveWatchSession? session = _session;
    final LiveStreamSummary? stream = _stream;
    if (session == null || stream == null) return null;
    final LivePipSnapshot snapshot = LivePipSnapshot(
      session: session,
      stream: stream,
      credentials: _credentials,
    );
    _session = null;
    _stream = null;
    _credentials = null;
    _title = null;
    _visible = false;
    notifyListeners();
    return snapshot;
  }

  /// 关闭小窗并断开会话。
  Future<void> close() async {
    final LiveWatchSession? session = _session;
    _session = null;
    _stream = null;
    _credentials = null;
    _title = null;
    _visible = false;
    notifyListeners();
    if (session != null) await session.disconnect();
  }

  /// 拖动后夹紧到 [bounds] 边界内（保留完整小窗，不允许拖出屏幕）。
  void move(Offset proposed, Size bounds) {
    final double maxX = (bounds.width - miniSize.width).clamp(0, bounds.width).toDouble();
    final double maxY =
        (bounds.height - miniSize.height).clamp(0, bounds.height).toDouble();
    final double dx = proposed.dx.clamp(0, maxX).toDouble();
    final double dy = proposed.dy.clamp(0, maxY).toDouble();
    _position = Offset(dx, dy);
    notifyListeners();
  }
}
