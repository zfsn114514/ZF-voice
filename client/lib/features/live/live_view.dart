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
              padding: const EdgeInsets.all(ZFSpacing.md),
              child: Row(
                children: <Widget>[
                  const Text('直播',
                      style: TextStyle(fontSize: ZFText.title, fontWeight: FontWeight.w600)),
                  const Spacer(),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: () => widget.feed.refresh(),
                    icon: Icon(Icons.refresh, size: 18, color: p.textSecondary),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md),
              child: ZFTextField(
                hint: '搜索直播',
                prefixIcon: Icons.search,
                onSubmitted: widget.feed.setQuery,
              ),
            ),
            const SizedBox(height: ZFSpacing.sm),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md),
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
                  const SizedBox(height: ZFSpacing.md),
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
                  else
                    for (final LiveStreamSummary item in widget.feed.visibleItems)
                      _LiveTile(
                        item: item,
                        onWatch: () => _openWatch(item),
                      ),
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
      padding: const EdgeInsets.all(ZFSpacing.md),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.md),
        border: Border.all(color: p.border),
      ),
      child: broadcasting
          ? _LiveStatus(broadcast: broadcast, onEnd: onEnd)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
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
                const SizedBox(height: ZFSpacing.sm),
                Wrap(
                  spacing: ZFSpacing.sm,
                  children: <Widget>[
                    for (final MapEntry<LivePublishSource, String> entry in const <LivePublishSource, String>{
                      LivePublishSource.camera: '摄像头',
                      LivePublishSource.screen: '屏幕共享',
                    }.entries)
                      ChoiceChip(
                        label: Text(entry.value,
                            style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary)),
                        selected: source == entry.key,
                        onSelected: (_) => onSourceChanged(entry.key),
                      ),
                  ],
                ),
                const SizedBox(height: ZFSpacing.sm),
                Wrap(
                  spacing: ZFSpacing.sm,
                  children: <Widget>[
                    for (final LiveQuality q in LivePolicy.qualities)
                      ChoiceChip(
                        label: Text(q.label,
                            style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary)),
                        selected: q.key == quality.key,
                        onSelected: (_) => onQualityChanged(q),
                      ),
                  ],
                ),
                const SizedBox(height: ZFSpacing.xs),
                Row(
                  children: <Widget>[
                    ChoiceChip(
                      label: Text('共享系统音频',
                          style:
                              TextStyle(fontSize: ZFText.caption, color: p.textPrimary)),
                      selected: false,
                      onSelected: LivePolicy.systemAudioSupported ? (_) {} : null,
                    ),
                    const SizedBox(width: ZFSpacing.sm),
                    Expanded(
                      child: Text(
                        LivePolicy.systemAudioUnsupportedReason,
                        style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: ZFSpacing.sm),
                ZFButton(
                  label: authed ? '开播' : '登录后开播',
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
            const Icon(Icons.circle, size: 10, color: ZFColors.live),
            const SizedBox(width: ZFSpacing.sm),
            Expanded(
              child: Text(broadcast.title ?? '直播中',
                  style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm)),
            ),
            Text('心跳 ${broadcast.heartbeatFailures}/${LivePolicy.maxHeartbeatFailures}',
                style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
          ],
        ),
        if (broadcast.notice != null)
          Padding(
            padding: const EdgeInsets.only(top: ZFSpacing.xs),
            child: Text(broadcast.notice!,
                style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
          ),
        const SizedBox(height: ZFSpacing.xs),
        Row(
          children: <Widget>[
            Icon(
              broadcast.publishingMic ? Icons.mic : Icons.mic_off,
              size: 14,
              color: broadcast.publishingMic ? ZFColors.online : ZFColors.muted,
            ),
            const SizedBox(width: ZFSpacing.xs),
            Icon(
              broadcast.publishingVideo ? Icons.videocam : Icons.videocam_off,
              size: 14,
              color: broadcast.publishingVideo ? ZFColors.online : ZFColors.muted,
            ),
          ],
        ),
        const SizedBox(height: ZFSpacing.sm),
        ZFButton(label: '结束直播', variant: ZFButtonVariant.danger, onPressed: onEnd),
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
    return Container(
      margin: const EdgeInsets.only(bottom: ZFSpacing.sm),
      padding: const EdgeInsets.all(ZFSpacing.sm),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.md),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 72,
            height: 44,
            decoration: BoxDecoration(
              color: p.overlay,
              borderRadius: BorderRadius.circular(ZFRadius.sm),
            ),
            child: const Icon(Icons.video_call_outlined, size: 22, color: ZFColors.muted),
          ),
          const SizedBox(width: ZFSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(item.title.isEmpty ? '未命名直播' : item.title,
                    style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm)),
                const SizedBox(height: 2),
                Text(
                  '${item.ownerName ?? '匿名主播'} · ${item.viewerCount} 人观看',
                  style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption),
                ),
              ],
            ),
          ),
          ZFButton(label: '观看', variant: ZFButtonVariant.subtle, onPressed: onWatch),
        ],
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
    return Scaffold(
      backgroundColor: p.background,
      appBar: _fullscreen
          ? null
          : AppBar(
              title: Text(widget.stream.title.isEmpty ? '直播' : widget.stream.title),
              actions: <Widget>[
                if (widget.onEnterPip != null)
                  IconButton(
                    tooltip: '小窗播放',
                    onPressed: _enterPip,
                    icon: const Icon(Icons.picture_in_picture_alt),
                  ),
                IconButton(
                  tooltip: '全屏',
                  onPressed: () => setState(() => _fullscreen = true),
                  icon: const Icon(Icons.fullscreen),
                ),
              ],
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(ZFSpacing.lg),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        const Icon(Icons.error_outline, color: ZFColors.error, size: 32),
                        const SizedBox(height: ZFSpacing.sm),
                        Text(_error!,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm)),
                        const SizedBox(height: ZFSpacing.md),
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
              : Column(
                  children: <Widget>[
                    Expanded(
                      child: Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          ColoredBox(
                            color: Colors.black,
                            child: session == null
                                ? const SizedBox.shrink()
                                : ListenableBuilder(
                                    listenable: session,
                                    builder: (BuildContext context, _) =>
                                        session.hasVideo
                                            ? VoiceScreenView(track: session.videoTrack)
                                            : const Center(
                                                child: Text('等待直播画面…',
                                                    style: TextStyle(color: ZFColors.muted)),
                                              ),
                                  ),
                          ),
                          if (session?.state == LiveMediaState.closed)
                            const Center(
                              child: Text('直播已断开',
                                  style: TextStyle(color: ZFColors.muted)),
                            ),
                          if (_fullscreen)
                            Positioned(
                              top: ZFSpacing.sm,
                              right: ZFSpacing.sm,
                              child: IconButton(
                                tooltip: '退出全屏',
                                onPressed: () => setState(() => _fullscreen = false),
                                icon: const Icon(Icons.fullscreen_exit, color: Colors.white),
                              ),
                            ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.all(ZFSpacing.md),
                      color: p.card,
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              '${widget.stream.ownerName ?? '匿名主播'} · ${_credentials?.viewerCount ?? 0} 人观看',
                              style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption),
                            ),
                          ),
                          const Icon(Icons.wifi_off, size: 14, color: ZFColors.muted),
                          const SizedBox(width: ZFSpacing.xs),
                          Text('弱网时画质档位自动下调',
                              style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption)),
                        ],
                      ),
                    ),
                  ],
                ),
    );
  }
}
