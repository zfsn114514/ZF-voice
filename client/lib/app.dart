import 'package:flutter/material.dart';

import 'package:zfvoice_client/ui/placeholder_pages.dart';

/// 应用主题与路由骨架。
///
/// 状态：仅工程骨架。账户、服务器发现、频道、语音、聊天、附件、
/// 屏幕共享与本机管理状态面板均为占位，不代表已实现功能。
///
/// 远端控制平面 v1 契约接入层已实现于 features/control_plane/（控制平面 56 个端点、
/// 主机数据面 7 个端点、分块上传与断点续传），但尚未接入界面：
/// 账户、服务器、频道、聊天、附件、直播等页面仍为占位。
abstract final class AppTheme {
  static const Color seedColor = Color(0xFF8B78FF);

  static ThemeData light() => ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seedColor,
          brightness: Brightness.light,
        ),
        useMaterial3: true,
      );

  static ThemeData dark() => ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seedColor,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      );
}

abstract final class ZFVoiceRoutes {
  static const String bootstrap = '/';
  static const String placeholder = '/placeholder';
}

class ZFVoiceApp extends StatelessWidget {
  const ZFVoiceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ZFVoice',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      initialRoute: ZFVoiceRoutes.bootstrap,
      onGenerateRoute: (RouteSettings settings) {
        final String name = settings.name ?? ZFVoiceRoutes.bootstrap;
        if (name == ZFVoiceRoutes.bootstrap) {
          return MaterialPageRoute<void>(
            settings: settings,
            builder: (_) => const BootstrapPage(),
          );
        }
        final String feature = name.startsWith('${ZFVoiceRoutes.placeholder}/')
            ? name.substring('${ZFVoiceRoutes.placeholder}/'.length)
            : 'unknown_route';
        return MaterialPageRoute<void>(
          settings: settings,
          builder: (_) => PlaceholderPage(feature: feature),
        );
      },
    );
  }
}
