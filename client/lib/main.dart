import 'package:flutter/material.dart';

void main() {
  runApp(const ZFVoiceApp());
}

class ZFVoiceApp extends StatelessWidget {
  const ZFVoiceApp({super.key});

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF8B78FF);
    return MaterialApp(
      title: 'ZFVoice',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.dark,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.light,
        ),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const BootstrapScreen(),
    );
  }
}

class BootstrapScreen extends StatelessWidget {
  const BootstrapScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.graphic_eq_rounded,
                    size: 42,
                    color: colors.primary,
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'ZFVoice',
                    style: Theme.of(context).textTheme.headlineLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.8,
                        ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '跨平台语音与社区客户端',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 24),
                  Text(
                    '基础工程已建立。下一阶段将接入账户认证、服务器发现、频道和 LiveKit 媒体连接。',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                          height: 1.6,
                        ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
