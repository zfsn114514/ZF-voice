/// 应用根组件（spec FR-01 / 任务 13 / 16）：
/// 启动即主界面，无登录墙；未登录灰态 + 登录入口；生命周期驱动背景暂停。
library;

import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../core/runtime_config.dart';
import '../design/components/basic.dart';
import '../design/components/panel.dart';
import '../design/tokens.dart';
import '../design/preview/design_preview_page.dart';
import '../design/theme.dart';
import '../design/components/video_background.dart';
import '../features/auth/auth_api.dart';
import '../features/auth/auth_controller.dart';
import '../features/auth/auth_panel.dart';
import '../features/auth/auth_models.dart';
import '../features/auth/social_login.dart';
import '../features/auth/token_store.dart';
import '../features/bootstrap/bootstrap_api.dart';
import '../features/bootstrap/bootstrap_controller.dart';
import '../features/channels/channel_models.dart';
import '../features/channels/channels_api.dart';
import '../features/channels/channels_controller.dart';
import '../features/chat/file_message_cache.dart';
import '../features/live/broadcast_controller.dart';
import '../features/live/live_api.dart';
import '../features/live/live_feed_controller.dart';
import '../features/live/live_view.dart';
import '../features/room/rejoin_store.dart';
import '../features/room/room_api.dart';
import '../features/room/room_controller.dart';
import '../features/voice/livekit_voice_gateway.dart';
import '../features/voice/voice_settings.dart';
import 'app_shell.dart';

class ZFVoiceApp extends StatefulWidget {
  const ZFVoiceApp({
    super.key,
    this.authController,
    this.tokenStore,
    this.authApi,
    this.bootstrapApi,
    this.controlPlaneBaseUrl,
    this.siteBaseUrl,
  });

  final AuthController? authController;
  final TokenStore? tokenStore;
  final AuthApi? authApi;
  final BootstrapApi? bootstrapApi;
  final String? controlPlaneBaseUrl;
  final String? siteBaseUrl;

  @override
  State<ZFVoiceApp> createState() => _ZFVoiceAppState();
}

class _ZFVoiceAppState extends State<ZFVoiceApp> with WidgetsBindingObserver {
  late final AuthController _auth;
  late final AuthApi _authApi;
  late final BootstrapApi _bootstrapApi;
  late final BootstrapController _bootstrap;
  late final ChannelsApi _channelsApi;
  late final ChannelsController _channels;
  late final RoomApi _roomApi;
  late final RoomController _room;
  late final LiveApi _liveApi;
  late final LiveFeedController _liveFeed;
  late final BroadcastController _broadcast;
  late final VideoBackgroundController _backgroundController;
  BuildContext? _panelContext;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final String mirror = widget.controlPlaneBaseUrl ??
        RuntimeConfig.injectedBaseUrl ??
        'https://zfvoice-control-plane.zfsn114514.workers.dev';
    final String site = widget.siteBaseUrl ?? RuntimeConfig.siteBaseUrl;
    _authApi = widget.authApi ??
        AuthApi(controlPlaneBaseUrl: mirror, siteBaseUrl: site);
    _auth = widget.authController ??
        AuthController(api: _authApi, tokenStore: widget.tokenStore ?? SecureTokenStore());
    _bootstrapApi = widget.bootstrapApi ?? BootstrapApi(siteBaseUrl: site);
    _bootstrap = BootstrapController(
      api: _bootstrapApi,
      onUnauthorized: _onUnauthorized,
    );
    _channelsApi = ChannelsApi(siteBaseUrl: site);
    _channels = ChannelsController(
      api: _channelsApi,
      cache: FileChannelsCache(),
      recentStore: FileRecentChannelsStore(),
      onUnauthorized: _onUnauthorized,
    );
    _roomApi = RoomApi(siteBaseUrl: site);
    _room = RoomController(
      auth: _auth,
      roomApi: _roomApi,
      gateway: LiveKitVoiceGateway(),
      settingsStore: FileVoiceSettingsStore(),
      rejoinStore: FileRejoinStore(),
      messageCache: FileMessageCache(),
    );
    _liveApi = LiveApi(
      siteBaseUrl: site,
      tokenProvider: () => _auth.isAuthenticated ? _auth.token : null,
    );
    _liveFeed = LiveFeedController(api: _liveApi);
    _broadcast = BroadcastController(api: _liveApi);
    _backgroundController = VideoBackgroundController();
    _auth.addListener(_onAuthChanged);
    unawaited(_channels.loadCache());
    unawaited(_bootstrap.loadCache());
    unawaited(_auth.restore().then((_) {
      _onAuthChanged();
      unawaited(_room.restoreIfNeeded());
    }));
    _initWindow();
  }

  Future<void> _initWindow() async {
    try {
      await windowManager.ensureInitialized();
      await windowManager.setMinimumSize(const Size(960, 600));
    } on Object {
      // 非桌面平台（如 Android）无窗口管理器，忽略。
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _backgroundController.handleAppLifecycle(state);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _auth.removeListener(_onAuthChanged);
    _bootstrap.dispose();
    _room.dispose();
    _liveFeed.dispose();
    _broadcast.dispose();
    _channelsApi.close();
    _roomApi.close();
    _liveApi.close();
    if (widget.authController == null) _authApi.close();
    if (widget.bootstrapApi == null) _bootstrapApi.close();
    super.dispose();
  }

  void _onAuthChanged() {
    if (!mounted) return;
    // 登录后带 Bearer 拉引导；未登录匿名拉公开频道。
    final String? token = _auth.isAuthenticated ? _auth.token : null;
    unawaited(_bootstrap.sync(token: token));
    unawaited(_channels.refresh(token: token));
  }

  /// 点击频道：记录最近访问；私有频道先弹口令，再进房。
  Future<void> _onChannelTap(ChannelSummary channel) async {
    await _channels.recordVisit(channel.id);
    if (channel.needPassword) {
      final String? password = await _askPassword(channel.name);
      if (password == null) return;
      await _room.join(channelId: channel.id, password: password);
    } else {
      await _room.join(channelId: channel.id);
    }
  }

  Future<String?> _askPassword(String channelName) async {
    final TextEditingController controller = TextEditingController();
    final String? result = await showZFSheet<String>(
      context: _panelContext!,
      title: '进入 $channelName',
      builder: (BuildContext sheetContext) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ZFTextField(
            controller: controller,
            label: '频道口令',
            hint: '输入私有频道口令',
            obscure: true,
            onSubmitted: (String value) => Navigator.of(sheetContext).pop(value),
          ),
          const SizedBox(height: ZFSpacing.md),
          ZFButton(
            label: '进入',
            onPressed: () => Navigator.of(sheetContext).pop(controller.text),
          ),
        ],
      ),
    );
    controller.dispose();
    final String? trimmed = result?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  /// 任一请求 401：清安全存储令牌、切未登录态、弹内部登录面板；本地缓存不丢。
  void _onUnauthorized() {
    _auth.reportUnauthorized();
    final BuildContext? panelContext = _panelContext;
    if (panelContext != null) _openAuthPanel(panelContext);
  }

  Future<void> _openAuthPanel(BuildContext context) async {
    await showZFSheet<void>(
      context: context,
      title: '登录 / 注册',
      builder: (sheetContext) => AuthPanelView(
        auth: _auth,
        onSocial: _handleSocial,
      ),
    );
  }

  Future<bool> _handleSocial(SocialProvider provider) async {
    try {
      final SocialLoginFlow flow = SocialLoginFlow();
      final AuthSession session = await flow.start(
        provider: provider,
        siteBaseUrl: RuntimeConfig.siteBaseUrl,
        api: _authApi,
      );
      await _auth.applySession(session);
      return true;
    } on Object catch (_) {
      if (!mounted) return false;
      final BuildContext? panelContext = _panelContext;
      // 面板上下文随子树重建，异步间隙内仅用于轻提示，已在 mounted 守卫内。
      // ignore: use_build_context_synchronously
      if (panelContext != null) ZFToast.show(panelContext, '社交登录失败，请重试', error: true);
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ZFVoice',
      debugShowCheckedModeBanner: false,
      theme: ZFTheme.dark(),
      darkTheme: ZFTheme.dark(),
      themeMode: ThemeMode.dark,
      routes: <String, WidgetBuilder>{
        designPreviewRoute: (_) => const DesignPreviewPage(),
      },
      home: Builder(
        builder: (BuildContext context) {
          _panelContext = context;
          return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            const ZFVideoBackground(),
            AppShell(
              auth: _auth,
              channels: _channels.channels,
              bootstrap: _bootstrap,
              channelsController: _channels,
              roomController: _room,
              livePane: LiveView(
                feed: _liveFeed,
                broadcast: _broadcast,
                api: _liveApi,
                auth: _auth,
              ),
              onLoginEntry: () => _openAuthPanel(context),
              onChannelTap: _onChannelTap,
              onOpenPreview: () => Navigator.of(context).pushNamed(designPreviewRoute),
              onMinimize: _minimize,
              onClose: _close,
              onDrag: _startDrag,
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _minimize() async {
    try {
      await windowManager.minimize();
    } on Object {
      // 非桌面平台忽略。
    }
  }

  Future<void> _close() async {
    try {
      await windowManager.close();
    } on Object {
      // 非桌面平台忽略。
    }
  }

  Future<void> _startDrag() async {
    try {
      await windowManager.startDragging();
    } on Object {
      // 非桌面平台忽略。
    }
  }
}
