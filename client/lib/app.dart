/// 应用主题、路由与根界面。
///
/// 状态：账户、服务器、频道、聊天、附件、直播与资料界面已接入
/// `features/control_plane/` 的真实 API 客户端；语音房间已通过
/// `features/voice/` 接入 LiveKit（连接、成员状态、麦克风开关与重连），
/// 设备选择/PTT/屏幕共享与本机管理 IPC 仍未实现。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/core/runtime_config.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/appearance_controller.dart';
import 'package:zfvoice_client/ui/auth_page.dart';
import 'package:zfvoice_client/ui/guide_page.dart';
import 'package:zfvoice_client/ui/home_shell.dart';
import 'package:zfvoice_client/ui/placeholder_pages.dart';
import 'package:zfvoice_client/ui/widgets/app_background.dart';

abstract final class AppTheme {
  static const Color seedColor = Color(0xFF8B78FF);

  static ThemeData light([Color seed = seedColor, Color? scaffold]) =>
      ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: scaffold,
        useMaterial3: true,
      );

  static ThemeData dark([Color seed = seedColor, Color? scaffold]) => ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: scaffold,
        useMaterial3: true,
      );
}

abstract final class ZFVoiceRoutes {
  static const String bootstrap = '/';
  static const String placeholder = '/placeholder';
}

class ZFVoiceApp extends StatefulWidget {
  const ZFVoiceApp({super.key, this.client, this.injectedBaseUrl});

  /// 测试或宿主注入的客户端；为 null 时按 `--dart-define` 创建并在退出时关闭。
  final ControlPlaneClient? client;

  /// 覆盖编译期注入的基址（测试用）。
  final String? injectedBaseUrl;

  @override
  State<ZFVoiceApp> createState() => _ZFVoiceAppState();
}

class _ZFVoiceAppState extends State<ZFVoiceApp> {
  ControlPlaneClient? _ownedClient;
  AppSessionController? _session;
  late final AppearanceController _appearance = AppearanceController();
  String? _configError;

  @override
  void initState() {
    super.initState();
    unawaited(_appearance.load());
    final ControlPlaneClient? injected = widget.client;
    if (injected != null) {
      _session = AppSessionController(client: injected);
      return;
    }
    final String? raw = widget.injectedBaseUrl ?? RuntimeConfig.injectedBaseUrl;
    if (raw == null) {
      return;
    }
    final Uri? uri = Uri.tryParse(raw);
    if (uri == null) {
      _configError = '基址不是合法的 URL';
      return;
    }
    try {
      final ControlPlaneClient client = ControlPlaneClient(baseUrl: uri);
      _ownedClient = client;
      _session = AppSessionController(client: client);
    } on ArgumentError {
      _configError = '必须为 https（仅本机回环地址允许 http），且不含凭据、查询串或片段';
    }
  }

  @override
  void dispose() {
    _session?.dispose();
    _ownedClient?.close();
    _appearance.dispose();
    super.dispose();
  }

  Widget _root() {
    final AppSessionController? session = _session;
    if (session == null) {
      return GuidePage(configError: _configError);
    }
    return ListenableBuilder(
      listenable: session,
      builder: (BuildContext context, _) {
        return session.isAuthenticated
            ? HomeShell(session: session, appearance: _appearance)
            : AuthPage(session: session);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _appearance,
      builder: (BuildContext context, _) {
        final bool hasBackground = _appearance.hasBackground;
        // 自定义背景生效时把 Scaffold 底色让给背景层；否则沿用主题默认底色。
        final Color? scaffold = hasBackground ? Colors.transparent : null;
        return MaterialApp(
          title: 'ZFVoice',
          debugShowCheckedModeBanner: false,
          themeMode: _appearance.mode.themeMode,
          theme: AppTheme.light(_appearance.accent.color, scaffold),
          darkTheme: AppTheme.dark(_appearance.accent.color, scaffold),
          builder: (BuildContext context, Widget? child) {
            final MediaQueryData media = MediaQuery.of(context);
            return MediaQuery(
              data: media.copyWith(
                disableAnimations:
                    media.disableAnimations || _appearance.reduceMotion,
              ),
              child: AppBackground(
                path: hasBackground ? _appearance.backgroundPath : null,
                opacity: _appearance.backgroundOpacity,
                blur: _appearance.backgroundBlur,
                child: child ?? const SizedBox.shrink(),
              ),
            );
          },
          initialRoute: ZFVoiceRoutes.bootstrap,
          onGenerateRoute: (RouteSettings settings) {
            final String name = settings.name ?? ZFVoiceRoutes.bootstrap;
            if (name == ZFVoiceRoutes.bootstrap) {
              return MaterialPageRoute<void>(
                settings: settings,
                builder: (_) => _root(),
              );
            }
            final String feature = name.startsWith(
              '${ZFVoiceRoutes.placeholder}/',
            )
                ? name.substring('${ZFVoiceRoutes.placeholder}/'.length)
                : 'unknown_route';
            return MaterialPageRoute<void>(
              settings: settings,
              builder: (_) => PlaceholderPage(feature: feature),
            );
          },
        );
      },
    );
  }
}
