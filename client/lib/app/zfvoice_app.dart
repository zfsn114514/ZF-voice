/// 应用根组件（spec FR-01 / 任务 13 / 16）：
/// 启动即主界面，无登录墙；未登录灰态 + 登录入口；生命周期驱动背景暂停。
library;

import 'dart:async' show unawaited;

import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:material_ui/material_ui.dart';
import 'package:prism_ui/prism_ui.dart' as p;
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
import '../features/live/live_media_session.dart';
import '../features/live/live_pip_controller.dart';
import '../features/live/live_pip_overlay.dart';
import '../features/live/live_view.dart';
import '../features/profile/profile_api.dart';
import '../features/profile/profile_controller.dart';
import '../features/profile/profile_pane.dart';
import '../features/room/rejoin_store.dart';
import '../features/room/local_room_api.dart';
import '../features/room/room_api.dart';
import '../features/room/room_controller.dart';
import '../features/control_plane/api_transport.dart';
import '../features/update/update_checker.dart';
import '../features/voice/livekit_voice_gateway.dart';
import '../features/voice/voice_settings.dart';
import '../state/appearance_controller.dart';
import 'app_shell.dart';
import 'ui_localizations.dart';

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
  late final LivePipController _pip;
  late final VideoBackgroundController _backgroundController;
  late final AppearanceController _appearance;
  late final ProfileApi _profileApi;
  late final ProfileController _profile;
  late final UpdateChecker _updateChecker;
  BuildContext? _panelContext;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final String mirror =
        widget.controlPlaneBaseUrl ??
        RuntimeConfig.injectedBaseUrl ??
        // 镜像控制平面的兜底地址走站点域名（/v1/* 由站点 Worker 反代）：
        // workers.dev 在部分地区被 DNS 污染 + SNI 阻断，直连会永远卡登录。
        'https://www.zfsnnb.dpdns.org';
    final String site = widget.siteBaseUrl ?? RuntimeConfig.siteBaseUrl;
    _authApi =
        widget.authApi ??
        AuthApi(controlPlaneBaseUrl: mirror, siteBaseUrl: site);
    _auth =
        widget.authController ??
        AuthController(
          api: _authApi,
          tokenStore: widget.tokenStore ?? SecureTokenStore(),
        );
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
      localRoomApi: LocalRoomApi(),
    );
    _liveApi = LiveApi(
      siteBaseUrl: site,
      tokenProvider: () => _auth.isAuthenticated ? _auth.token : null,
    );
    _liveFeed = LiveFeedController(api: _liveApi);
    _broadcast = BroadcastController(api: _liveApi);
    _pip = LivePipController();
    _backgroundController = VideoBackgroundController();
    _appearance = AppearanceController();
    unawaited(_appearance.load());
    _profileApi = ProfileApi(
      siteBaseUrl: site,
      tokenProvider: () => _auth.isAuthenticated ? _auth.token : null,
    );
    _profile = ProfileController(api: _profileApi, auth: _auth);
    _updateChecker = UpdateChecker(transport: IoApiTransport());
    _auth.addListener(_onAuthChanged);
    unawaited(_channels.loadCache());
    unawaited(_bootstrap.loadCache());
    unawaited(
      _auth.restore().then((_) {
        _onAuthChanged();
        unawaited(_room.restoreIfNeeded());
      }),
    );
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
    _pip.dispose();
    _appearance.dispose();
    _profile.dispose();
    _updateChecker.dispose();
    _channelsApi.close();
    _roomApi.close();
    _liveApi.close();
    _profileApi.close();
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
            onSubmitted: (String value) =>
                Navigator.of(sheetContext).pop(value),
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
      builder: (sheetContext) =>
          AuthPanelView(auth: _auth, onSocial: _handleSocial),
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
      if (panelContext != null) {
        // ignore: use_build_context_synchronously
        ZFToast.show(panelContext, '社交登录失败，请重试', error: true);
      }
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // prism 主题随外观设置（种子色 / 配色风格 / 玻璃 / 主题模式）实时重建。
    return ListenableBuilder(
      listenable: _appearance,
      builder: (BuildContext context, _) => _buildPrismApp(),
    );
  }

  Widget _buildPrismApp() {
    final p.ThemeMode themeMode = switch (_appearance.mode) {
      AppAppearanceMode.system => p.ThemeMode.system,
      AppAppearanceMode.light => p.ThemeMode.light,
      AppAppearanceMode.dark => p.ThemeMode.dark,
    };
    return p.PrismApp(
      title: 'ZFVoice',
      debugShowCheckedModeBanner: false,
      themeMode: themeMode,
      theme: ZFTheme.prismTheme(
        brightness: Brightness.light,
        accent: _appearance.seed,
        style: _appearance.colorStyle,
      ),
      darkTheme: ZFTheme.prismTheme(
        brightness: Brightness.dark,
        accent: _appearance.seed,
        style: _appearance.colorStyle,
      ),
      liquidGlass: _appearance.glass.quality,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const <Locale>[Locale('zh', 'CN'), Locale('en', 'US')],
      localizationsDelegates: const <LocalizationsDelegate<Object>>[
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        // prism_ui 组件（NavigationSidebar 等）的文案来源，缺失时宽屏主界面直接抛错。
        ZfUiLocalizations.delegate,
      ],
      onGenerateRoute: (RouteSettings settings) {
        if (settings.name == designPreviewRoute) {
          return MaterialPageRoute<void>(
            settings: settings,
            builder: (_) => const DesignPreviewPage(),
          );
        }
        return null;
      },
      // 把 prism 主题桥接成 Material ThemeData：旧页面照旧 Theme.of(context) /
      // ZFPaletteExtension.of(context) 就能拿到与 FlClash 一致的色板。
      builder: (BuildContext context, Widget? child) {
        final Size viewSize = MediaQuery.sizeOf(context);
        // prism_ui 的 Scaffold / Sheet / 滚动行为会读取 ViewScope，缺失时同样抛错。
        return p.ViewScope(
          size: viewSize,
          isMobile: viewSize.width < 600,
          child: Theme(
            data: ZFTheme.materialFromPrism(context),
            child: Stack(
              children: <Widget>[
                if (child != null) child,
                LivePipOverlay(controller: _pip, onRestore: _restorePip),
              ],
            ),
          ),
        );
      },
      home: Builder(
        builder: (BuildContext context) {
          _panelContext = context;
          final ZFPalette palette = ZFPaletteExtension.of(context).palette;
          return Stack(
            fit: StackFit.expand,
            children: <Widget>[
              // 纯色底：背景层（视频/图片）透明或被遮挡时仍保证主题底色。
              ColoredBox(color: palette.background),
              ListenableBuilder(
                listenable: _backgroundController,
                builder: (BuildContext context, _) => ListenableBuilder(
                  listenable: _appearance,
                  builder: (BuildContext context, _) => ZFVideoBackground(
                    imagePath: _appearance.backgroundPath,
                    videoPath: _appearance.backgroundVideoPath,
                    paused: _backgroundController.paused,
                    opacity: _appearance.backgroundOpacity,
                    blur: _appearance.backgroundBlur,
                    maskOpacity: _appearance.backgroundMask,
                  ),
                ),
              ),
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
                  pip: _pip,
                ),
                profilePane: _profilePane(),
                onOpenProfile: () => showZFSheet<void>(
                  context: context,
                  title: '我的 / 设置',
                  // 弹层内部由 showZFSheet 自带的滚动容器负责滚动，这里不再嵌套 ListView 滚动。
                  builder: (_) => _profilePane(embedded: true),
                ),
                onLoginEntry: () => _openAuthPanel(context),
                onChannelTap: _onChannelTap,
                onOpenPreview: () =>
                    Navigator.of(context).pushNamed(designPreviewRoute),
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

  /// 小窗「还原」：取回会话快照并重新压入观看页，会话不再由小窗持有。
  void _restorePip() {
    final LivePipSnapshot? snapshot = _pip.takeForRestore();
    if (snapshot == null) return;
    final BuildContext? panelContext = _panelContext;
    if (panelContext == null) return;
    Navigator.of(panelContext).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => LiveWatchPage(
          api: _liveApi,
          stream: snapshot.stream,
          existingSession: snapshot.session,
          existingCredentials: snapshot.credentials,
          onEnterPip: (LiveWatchSession session, LiveCredentials? credentials) {
            _pip.enter(
              session: session,
              stream: snapshot.stream,
              credentials: credentials,
            );
            Navigator.of(panelContext).pop();
          },
        ),
      ),
    );
  }

  ProfilePane _profilePane({bool embedded = false}) => ProfilePane(
    profile: _profile,
    appearance: _appearance,
    updateChecker: _updateChecker,
    auth: _auth,
    embedded: embedded,
  );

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
