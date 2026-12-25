import 'package:flutter/material.dart';

/// 明确标注为「占位」的骨架页面。
///
/// 严禁在此添加伪装成已实现账户、频道、语音、聊天或管理功能的交互控件。

class BootstrapPage extends StatelessWidget {
  const BootstrapPage({super.key});

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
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
                children: <Widget>[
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
                  const PlaceholderBadge(),
                  const SizedBox(height: 12),
                  Text(
                    '当前为工程骨架与本地状态模型占位页面。'
                    '账户、服务器发现、频道、语音、聊天、附件、屏幕共享'
                    '以及本机管理 IPC 连接均未实现，界面不提供上述功能入口。',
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

/// 通用占位页面：用于尚未实现的路由，不渲染任何业务控件。
class PlaceholderPage extends StatelessWidget {
  const PlaceholderPage({super.key, required this.feature});

  final String feature;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('占位页面')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const PlaceholderBadge(),
                  const SizedBox(height: 16),
                  Text(
                    '功能未实现：$feature',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '此页面仅用于路由骨架占位，未接通任何账户、频道、语音、'
                    '聊天或本机管理 IPC 能力。',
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

class PlaceholderBadge extends StatelessWidget {
  const PlaceholderBadge({super.key, this.label = '占位 · 未实现'});

  final String label;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: colors.tertiaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: colors.onTertiaryContainer,
            ),
      ),
    );
  }
}
