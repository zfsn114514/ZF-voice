/// 应用根组件（spec FR-01 / 任务 13 / 16）：
/// 启动即主界面，无登录墙；未登录灰态 + 登录入口；生命周期驱动背景暂停。
library;

import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../core/runtime_config.dart';
import '../design/components/panel.dart';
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
  late final VideoBackgroundController _backgroundController;
  BuildContext? _panelContext;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final String mirror = widget.controlPlaneBaseUrl ??
        RuntimeConfig.injectedBaseUrl ??
        'https://zfvoice-control-plane.zfsn114514.workers.dev';
    _authApi = widget.authApi ??
        AuthApi(
          controlPlaneBaseUrl: mirror,
          siteBaseUrl: widget.siteBaseUrl ?? RuntimeConfig.siteBaseUrl,
        );
    _auth = widget.authController ??
        AuthController(api: _authApi, tokenStore: widget.tokenStore ?? SecureTokenStore());
    _bootstrapApi = widget.bootstrapApi ??
        BootstrapApi(siteBaseUrl: widget.siteBaseUrl ?? RuntimeConfig.siteBaseUrl);
    _bootstrap = BootstrapController(
      api: _bootstrapApi,
      onUnauthorized: _onUnauthorized,
    );
    _backgroundController = VideoBackgroundController();
    _auth.addListener(_onAuthChanged);
    unawaited(_bootstrap.loadCache());
    unawaited(_auth.restore().then((_) => _onAuthChanged()));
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
    if (widget.authController == null) _authApi.close();
    if (widget.bootstrapApi == null) _bootstrapApi.close();
    super.dispose();
  }

  void _onAuthChanged() {
    if (!mounted) return;
    // 登录后带 Bearer 拉引导；未登录匿名拉公开频道。
    unawaited(_bootstrap.sync(token: _auth.isAuthenticated ? _auth.token : null));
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
              channels: const <ChannelSummary>[],
              bootstrap: _bootstrap,
              onLoginEntry: () => _openAuthPanel(context),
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
