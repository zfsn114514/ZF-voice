/// 直播视图（FR-10 / AC-19）：广场列表（搜索 / 刷新 / 排序）+ 开播面板 + 观看页。
///
/// 媒体画面渲染复用语音链路；本文件只做站点登记、令牌获取、状态与提示。
library;

import 'package:material_ui/material_ui.dart';

import '../../core/errors.dart';
import '../../design/components/basic.dart';
import '../../design/components/panel.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../auth/auth_controller.dart';
import '../voice/voice_screen_view.dart';
import 'broadcast_controller.dart';
import 'live_api.dart';
import 'live_feed_controller.dart';
import 'live_media_session.dart';
import 'live_pip_controller.dart';
import 'live_policy.dart';

class LiveView extends StatefulWidget {
  const LiveView({
    super.key,
    required this.feed,
    required this.broadcast,
    required this.api,
    required this.auth,
    required this.pip,
  });

  final LiveFeedController feed;
  final BroadcastController broadcast;
  final LiveApi api;
  final AuthController auth;
  final LivePipController pip;

  @override
  State<LiveView> createState() => _LiveViewState();
}

class _LiveViewState extends State<LiveView> {
  final TextEditingController _title = TextEditingController();
  LiveQuality _quality = LivePolicy.defaultQuality;
  LivePublishSource _source = LivePublishSource.camera;
  String? _titleError;

  @override
  void initState() {
    super.initState();
    widget.feed.refresh();
    widget.feed.startAutoRefresh();
  }

  @override
  void dispose() {
    widget.feed.stopAutoRefresh();
    _title.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    final String? reason = widget.broadcast.validateTitle(_title.text);
    if (reason != null) {
      setState(() => _titleError = reason);
      return;
    }
    setState(() => _titleError = null);
    try {
      await widget.broadcast.start(
        title: _title.text,
        quality: _quality,
        source: _source,
      );
      if (mounted) ZFToast.show(context, '直播已开始');
    } on ApiFailure catch (err) {
      if (mounted) ZFToast.show(context, err.safeMessage, error: true);
    } on Object {
      if (mounted) ZFToast.show(context, '开播失败，请重试', error: true);
    }
  }

  Future<void> _end() async {
    await widget.broadcast.end();
    if (mounted) ZFToast.show(context, widget.broadcast.notice ?? '直播已结束');
  }

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final bool authed = widget.auth.isAuthenticated;
    final bool broadcasting = widget.broadcast.isLive;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[widget.feed, widget.broadcast]),
      builder: (BuildContext context, _) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, ZFSpacing.md, ZFSpacing.md, ZFSpacing.sm),
              child: Row(
                children: <Widget>[
                  const Text('直播',
                      style: TextStyle(
                          fontSize: ZFText.headline,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3)),
                  const SizedBox(width: ZFSpacing.sm),
                  if (widget.feed.items.isNotEmpty)
                    _CountPill(text: '${widget.feed.items.length} 场进行中'),
                  const Spacer(),
                  _RoundIcon(
                    icon: Icons.refresh,
                    tooltip: '刷新',
                    onTap: () => widget.feed.refresh(),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.lg),
              child: ZFTextField(
                hint: '搜索直播',
                prefixIcon: Icons.search,
                onSubmitted: widget.feed.setQuery,
              ),
            ),
            const SizedBox(height: ZFSpacing.sm),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, ZFSpacing.xs, ZFSpacing.lg, ZFSpacing.lg),
                children: <Widget>[
                  _BroadcasterCard(
                    authed: authed,
                    broadcasting: broadcasting,
                    titleController: _title,
                    titleError: _titleError,
                    quality: _quality,
                    source: _source,
                    onQualityChanged: (LiveQuality q) => setState(() => _quality = q),
                    onSourceChanged: (LivePublishSource s) => setState(() => _source = s),
                    onStart: _start,
                    onEnd: _end,
                    broadcast: widget.broadcast,
                  ),
                  const SizedBox(height: ZFSpacing.lg),
                  if (widget.feed.lastError != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: ZFSpacing.sm),
                      child: Text(widget.feed.lastError!,
                          style: TextStyle(color: ZFColors.error, fontSize: ZFText.caption)),
                    ),
                  if (widget.feed.items.isEmpty && !widget.feed.loading)
                    ZFEmptyState(
                      icon: Icons.video_call_outlined,
                      title: '暂无进行中的直播',
                      subtitle: authed ? '开播后会出现在这里' : '登录后可开播',
                    )
                  else ...<Widget>[
                    Padding(
                      padding: const EdgeInsets.only(bottom: ZFSpacing.sm),
                      child: Text('正在直播',
                          style: TextStyle(
                              fontSize: ZFText.caption,
                              fontWeight: FontWeight.w600,
                              color: p.textSecondary)),
                    ),
                    for (final LiveStreamSummary item in widget.feed.visibleItems)
                      _LiveTile(
                        item: item,
                        onWatch: () => _openWatch(item),
                      ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  void _openWatch(LiveStreamSummary stream) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => LiveWatchPage(
          api: widget.api,
          stream: stream,
          onEnterPip: (LiveWatchSession session, LiveCredentials? credentials) {
            widget.pip.enter(session: session, stream: stream, credentials: credentials);
            Navigator.of(context).pop();
          },
        ),
      ),
    );
  }
}

/// 开播 / 结束面板。
class _BroadcasterCard extends StatelessWidget {
  const _BroadcasterCard({
    required this.authed,
    required this.broadcasting,
    required this.titleController,
    required this.titleError,
    required this.quality,
    required this.source,
    required this.onQualityChanged,
    required this.onSourceChanged,
    required this.onStart,
    required this.onEnd,
    required this.broadcast,
  });

  final bool authed;
  final bool broadcasting;
  final TextEditingController titleController;
  final String? titleError;
  final LiveQuality quality;
  final LivePublishSource source;
  final ValueChanged<LiveQuality> onQualityChanged;
  final ValueChanged<LivePublishSource> onSourceChanged;
  final VoidCallback onStart;
  final VoidCallback onEnd;
  final BroadcastController broadcast;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Container(
      padding: const EdgeInsets.all(ZFSpacing.lg),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.lg),
        border: Border.all(color: p.border),
      ),
      child: broadcasting
          ? _LiveStatus(broadcast: broadcast, onEnd: onEnd)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(Icons.videocam_outlined, size: 18, color: p.textSecondary),
                    const SizedBox(width: ZFSpacing.sm),
                    Text('开播',
                        style: TextStyle(
                            fontSize: ZFText.bodySm,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary)),
                    const Spacer(),
                    Text('观众上限 ${LivePolicy.viewerSoftLimit} 人',
                        style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
                  ],
                ),
                const SizedBox(height: ZFSpacing.md),
                ZFTextField(
                  controller: titleController,
                  label: '直播标题',
                  hint: '填写直播标题（必填，24 字以内）',
                  maxLength: LivePolicy.titleMaxLength,
                ),
                if (titleError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: ZFSpacing.xs),
                    child: Text(titleError!,
                        style: TextStyle(color: ZFColors.error, fontSize: ZFText.caption)),
                  ),
                const SizedBox(height: ZFSpacing.md),
                _PickRow(
                  label: '画面来源',
                  options: const <String, LivePublishSource>{
                    '摄像头': LivePublishSource.camera,
                    '屏幕共享': LivePublishSource.screen,
                  },
                  isSelected: (LivePublishSource s) => source == s,
                  onPick: onSourceChanged,
                ),
                const SizedBox(height: ZFSpacing.sm),
                _PickRow(
                  label: '画质',
                  options: <String, LiveQuality>{
                    for (final LiveQuality q in LivePolicy.qualities) q.label: q,
                  },
                  isSelected: (LiveQuality q) => q.key == quality.key,
                  onPick: onQualityChanged,
                ),
                const SizedBox(height: ZFSpacing.sm),
                Row(
                  children: <Widget>[
                    const _PickPill(label: '共享系统音频', selected: false, disabled: true),
                    const SizedBox(width: ZFSpacing.sm),
                    Expanded(
                      child: Text(
                        LivePolicy.systemAudioUnsupportedReason,
                        style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: ZFSpacing.lg),
                ZFButton(
                  label: authed ? '开播' : '登录后开播',
                  icon: Icons.sensors,
                  expand: true,
                  onPressed: authed ? onStart : null,
                ),
              ],
            ),
    );
  }
}

class _LiveStatus extends StatelessWidget {
  const _LiveStatus({required this.broadcast, required this.onEnd});

  final BroadcastController broadcast;
  final VoidCallback onEnd;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            const _LivePill(),
            const SizedBox(width: ZFSpacing.sm),
            Expanded(
              child: Text(broadcast.title ?? '直播中',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: p.textPrimary, fontSize: ZFText.body, fontWeight: FontWeight.w600)),
            ),
            _CountPill(text: '心跳 ${broadcast.heartbeatFailures}/${LivePolicy.maxHeartbeatFailures}'),
          ],
        ),
        if (broadcast.notice != null)
          Padding(
            padding: const EdgeInsets.only(top: ZFSpacing.sm),
            child: Text(broadcast.notice!,
                style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
          ),
        const SizedBox(height: ZFSpacing.md),
        Row(
          children: <Widget>[
            _StatusDot(
              icon: broadcast.publishingMic ? Icons.mic : Icons.mic_off,
              label: broadcast.publishingMic ? '麦克风已发布' : '麦克风未发布',
              on: broadcast.publishingMic,
            ),
            const SizedBox(width: ZFSpacing.sm),
            _StatusDot(
              icon: broadcast.publishingVideo ? Icons.videocam : Icons.videocam_off,
              label: broadcast.publishingVideo ? '画面已发布' : '画面未发布',
              on: broadcast.publishingVideo,
            ),
          ],
        ),
        const SizedBox(height: ZFSpacing.lg),
        ZFButton(label: '结束直播', variant: ZFButtonVariant.danger, expand: true, onPressed: onEnd),
      ],
    );
  }
}

class _LiveTile extends StatelessWidget {
  const _LiveTile({required this.item, required this.onWatch});

  final LiveStreamSummary item;
  final VoidCallback onWatch;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Padding(
      padding: const EdgeInsets.only(bottom: ZFSpacing.sm),
      child: Material(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.lg),
        child: InkWell(
          borderRadius: BorderRadius.circular(ZFRadius.lg),
          hoverColor: p.overlay,
          onTap: onWatch,
          child: Container(
            padding: const EdgeInsets.all(ZFSpacing.sm + 2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(ZFRadius.lg),
              border: Border.all(color: p.border),
            ),
            child: Row(
              children: <Widget>[
                Container(
                  width: 88,
                  height: 52,
                  decoration: BoxDecoration(
                    color: p.overlay,
                    borderRadius: BorderRadius.circular(ZFRadius.sm + 2),
                  ),
                  child: const Icon(Icons.videocam_outlined, size: 24, color: ZFColors.muted),
                ),
                const SizedBox(width: ZFSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          const _LivePill(),
                          const SizedBox(width: ZFSpacing.xs + 2),
                          Expanded(
                            child: Text(item.title.isEmpty ? '未命名直播' : item.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    color: p.textPrimary,
                                    fontSize: ZFText.bodySm + 1,
                                    fontWeight: FontWeight.w600)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: <Widget>[
                          Icon(Icons.person_outline, size: 13, color: p.textSecondary),
                          const SizedBox(width: 3),
                          Flexible(
                            child: Text(item.ownerName ?? '匿名主播',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
                          ),
                          const SizedBox(width: ZFSpacing.sm),
                          Icon(Icons.visibility_outlined, size: 13, color: p.textSecondary),
                          const SizedBox(width: 3),
                          Text('${item.viewerCount} 人观看',
                              style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: ZFSpacing.sm),
                ZFButton(label: '观看', variant: ZFButtonVariant.subtle, onPressed: onWatch),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 页头计数胶囊。
class _CountPill extends StatelessWidget {
  const _CountPill({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.sm + 2, vertical: 3),
      decoration: BoxDecoration(
        color: p.overlay,
        borderRadius: BorderRadius.circular(ZFRadius.full),
      ),
      child: Text(text, style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
    );
  }
}

/// 圆形图标按钮（FlClash 页头用的轻量按钮）。
class _RoundIcon extends StatelessWidget {
  const _RoundIcon({required this.icon, required this.tooltip, required this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: p.overlay,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox(
            width: 36,
            height: 36,
            child: Icon(icon, size: 18, color: p.textPrimary),
          ),
        ),
      ),
    );
  }
}

/// 「直播中」红色胶囊徽标。
class _LivePill extends StatelessWidget {
  const _LivePill();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: ZFColors.live.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(ZFRadius.full),
        border: Border.all(color: ZFColors.live.withValues(alpha: 0.5)),
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(Icons.circle, size: 7, color: ZFColors.live),
          SizedBox(width: 4),
          Text('直播中',
              style: TextStyle(
                  fontSize: 10, fontWeight: FontWeight.w700, color: ZFColors.live)),
        ],
      ),
    );
  }
}

/// 推流状态胶囊（麦克风 / 画面）。
class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.icon, required this.label, required this.on});

  final IconData icon;
  final String label;
  final bool on;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color fg = on ? ZFColors.online : ZFColors.muted;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.sm, vertical: 5),
      decoration: BoxDecoration(
        color: on ? ZFColors.online.withValues(alpha: 0.14) : p.overlay,
        borderRadius: BorderRadius.circular(ZFRadius.full),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 14, color: fg),
          const SizedBox(width: 5),
          Text(label,
              style: TextStyle(
                  fontSize: ZFText.caption,
                  color: on ? p.textPrimary : p.textSecondary,
                  fontWeight: on ? FontWeight.w600 : FontWeight.w400)),
        ],
      ),
    );
  }
}

/// 胶囊选择行：标签 + 一组 _PickPill。
class _PickRow<T> extends StatelessWidget {
  const _PickRow({
    required this.label,
    required this.options,
    required this.isSelected,
    required this.onPick,
  });

  final String label;
  final Map<String, T> options;
  final bool Function(T value) isSelected;
  final ValueChanged<T> onPick;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        SizedBox(
          width: 64,
          child: Text(label, style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
        ),
        Expanded(
          child: Wrap(
            spacing: ZFSpacing.sm,
            runSpacing: ZFSpacing.xs,
            children: <Widget>[
              for (final MapEntry<String, T> entry in options.entries)
                _PickPill(
                  label: entry.key,
                  selected: isSelected(entry.value),
                  onTap: () => onPick(entry.value),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 胶囊选项（选中态主色描边 + 半透明填充）。
class _PickPill extends StatelessWidget {
  const _PickPill({
    required this.label,
    required this.selected,
    this.onTap,
    this.disabled = false,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color primary = Theme.of(context).colorScheme.primary;
    return Opacity(
      opacity: disabled ? 0.4 : 1,
      child: Material(
        color: selected ? primary.withValues(alpha: 0.16) : p.overlay,
        borderRadius: BorderRadius.circular(ZFRadius.full),
        child: InkWell(
          borderRadius: BorderRadius.circular(ZFRadius.full),
          onTap: disabled ? null : onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md, vertical: 5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(ZFRadius.full),
              border: Border.all(color: selected ? primary : p.border),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: ZFText.caption,
                color: selected ? p.textPrimary : p.textSecondary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 观看页：取订阅令牌 → 连 LiveKit 房订阅音视频轨道并真渲染；429 原样提示；断线可重试。
///
/// 支持从小窗还原进入（[existingSession] 已由 PiP 控制器接管后交回），
/// 也可在页面内把会话交给 PiP（[onEnterPip]），页面出栈不断开小窗里的会话。
class LiveWatchPage extends StatefulWidget {
  const LiveWatchPage({
    super.key,
    required this.api,
    required this.stream,
    this.existingSession,
    this.existingCredentials,
    this.onEnterPip,
  });

  final LiveApi api;
  final LiveStreamSummary stream;

  /// 从小窗还原时带回来的既有会话；为空表示本页自行建连。
  final LiveWatchSession? existingSession;
  final LiveCredentials? existingCredentials;

  /// 进入小窗回调；参数为当前会话与已取到的凭证。
  final void Function(LiveWatchSession session, LiveCredentials? credentials)?
      onEnterPip;

  @override
  State<LiveWatchPage> createState() => _LiveWatchPageState();
}

class _LiveWatchPageState extends State<LiveWatchPage> {
  LiveCredentials? _credentials;
  LiveWatchSession? _session;
  String? _error;
  bool _loading = true;
  bool _fullscreen = false;

  /// 会话已交给 PiP 控制器：页面 dispose 时不再断开。
  bool _handoffToPip = false;

  @override
  void initState() {
    super.initState();
    final LiveWatchSession? existing = widget.existingSession;
    if (existing != null) {
      _session = existing;
      _credentials = widget.existingCredentials;
      _loading = false;
    } else {
      _bootstrap();
    }
  }

  @override
  void dispose() {
    if (!_handoffToPip) _session?.dispose();
    super.dispose();
  }

  void _enterPip() {
    final LiveWatchSession? session = _session;
    if (session == null || widget.onEnterPip == null) return;
    _handoffToPip = true;
    widget.onEnterPip!(session, _credentials);
  }

  Future<void> _bootstrap() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final LiveCredentials creds = await widget.api.watchToken(widget.stream.id);
      if (!mounted) return;
      if (creds.livekitUrl == null || creds.livekitUrl!.isEmpty) {
        throw const ApiFailure(code: 'protocol', message: '直播地址未下发，请稍后重试');
      }
      final LiveWatchSession session = LiveWatchSession();
      _session = session;
      await session.connect(url: creds.livekitUrl!, token: creds.token);
      if (!mounted) return;
      if (session.state == LiveMediaState.error) {
        throw ApiFailure(code: 'media', message: session.errorMessage ?? '连接直播失败');
      }
      setState(() {
        _credentials = creds;
        _loading = false;
      });
    } on ApiFailure catch (err) {
      await _session?.disconnect();
      _session = null;
      if (!mounted) return;
      setState(() {
        _error = err.safeMessage;
        _loading = false;
      });
    } on Object {
      await _session?.disconnect();
      _session = null;
      if (!mounted) return;
      setState(() {
        _error = '连接直播失败，请稍后重试';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final LiveWatchSession? session = _session;
    final String title = widget.stream.title.isEmpty ? '直播' : widget.stream.title;
    return Scaffold(
      backgroundColor: Colors.black,
      body: _loading
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white70),
                  const SizedBox(height: ZFSpacing.md),
                  Text('正在连接直播…',
                      style: TextStyle(color: Colors.white.withValues(alpha: 0.7), fontSize: ZFText.bodySm)),
                ],
              ),
            )
          : _error != null
              ? Center(
                  child: Container(
                    margin: const EdgeInsets.all(ZFSpacing.xl),
                    padding: const EdgeInsets.all(ZFSpacing.xl),
                    decoration: BoxDecoration(
                      color: p.card,
                      borderRadius: BorderRadius.circular(ZFRadius.lg),
                      border: Border.all(color: p.border),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        const Icon(Icons.error_outline, color: ZFColors.error, size: 32),
                        const SizedBox(height: ZFSpacing.sm),
                        Text(_error!,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm)),
                        const SizedBox(height: ZFSpacing.lg),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            ZFButton(label: '返回', onPressed: () => Navigator.of(context).pop()),
                            const SizedBox(width: ZFSpacing.sm),
                            ZFButton(
                              label: '重试',
                              variant: ZFButtonVariant.subtle,
                              onPressed: _bootstrap,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                )
              : Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    ColoredBox(
                      color: Colors.black,
                      child: session == null
                          ? const SizedBox.shrink()
                          : ListenableBuilder(
                              listenable: session,
                              builder: (BuildContext context, _) => session.hasVideo
                                  ? VoiceScreenView(track: session.videoTrack)
                                  : const Center(
                                      child: Text('等待直播画面…',
                                          style: TextStyle(color: ZFColors.muted)),
                                    ),
                            ),
                    ),
                    if (session?.state == LiveMediaState.closed)
                      const Center(
                        child: Text('直播已断开', style: TextStyle(color: ZFColors.muted)),
                      ),
                    // 顶部悬浮控制层（FlClash 观看页观感：圆角图标 + 标题 + 直播胶囊）
                    Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      child: _GlassBar(
                        child: Row(
                          children: <Widget>[
                            _WatchIcon(
                              icon: _fullscreen ? Icons.fullscreen_exit : Icons.arrow_back,
                              tooltip: _fullscreen ? '退出全屏' : '返回',
                              onTap: () {
                                if (_fullscreen) {
                                  setState(() => _fullscreen = false);
                                } else {
                                  Navigator.of(context).maybePop();
                                }
                              },
                            ),
                            const SizedBox(width: ZFSpacing.sm),
                            const _LivePill(),
                            const SizedBox(width: ZFSpacing.sm),
                            Expanded(
                              child: Text(title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: ZFText.bodySm,
                                      fontWeight: FontWeight.w600)),
                            ),
                            if (widget.onEnterPip != null)
                              _WatchIcon(
                                icon: Icons.picture_in_picture_alt,
                                tooltip: '小窗播放',
                                onTap: _enterPip,
                              ),
                            if (!_fullscreen) ...[
                              const SizedBox(width: ZFSpacing.xs),
                              _WatchIcon(
                                icon: Icons.fullscreen,
                                tooltip: '全屏',
                                onTap: () => setState(() => _fullscreen = true),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    // 底部信息条
                    Positioned(
                      left: ZFSpacing.md,
                      right: ZFSpacing.md,
                      bottom: ZFSpacing.md,
                      child: _GlassBar(
                        radius: ZFRadius.lg,
                        padding: const EdgeInsets.symmetric(
                            horizontal: ZFSpacing.md, vertical: ZFSpacing.sm),
                        child: Row(
                          children: <Widget>[
                            const Icon(Icons.person_outline, size: 15, color: Colors.white70),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                widget.stream.ownerName ?? '匿名主播',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    color: Colors.white, fontSize: ZFText.caption),
                              ),
                            ),
                            const SizedBox(width: ZFSpacing.md),
                            const Icon(Icons.visibility_outlined, size: 15, color: Colors.white70),
                            const SizedBox(width: 4),
                            Text('${_credentials?.viewerCount ?? 0} 人观看',
                                style: const TextStyle(
                                    color: Colors.white, fontSize: ZFText.caption)),
                            const Spacer(),
                            const Icon(Icons.wifi_off, size: 13, color: Colors.white54),
                            const SizedBox(width: 4),
                            const Text('弱网时画质档位自动下调',
                                style: TextStyle(color: Colors.white60, fontSize: 10)),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }
}

/// 观看页顶/底浮层底板：半透明黑 + 模糊，圆角胶囊观感。
class _GlassBar extends StatelessWidget {
  const _GlassBar({
    required this.child,
    this.radius = ZFRadius.full,
    this.padding = const EdgeInsets.symmetric(horizontal: ZFSpacing.sm, vertical: ZFSpacing.xs),
  });

  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.all(ZFSpacing.sm),
      padding: padding,
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.42),
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: child,
    );
  }
}

/// 观看页悬浮图标按钮。
class _WatchIcon extends StatelessWidget {
  const _WatchIcon({required this.icon, required this.tooltip, required this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: SizedBox(
          width: 34,
          height: 34,
          child: Icon(icon, size: 19, color: Colors.white, semanticLabel: tooltip),
        ),
      ),
    );
  }
}
