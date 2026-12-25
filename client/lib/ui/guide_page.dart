/// 未配置控制平面基址时的引导页。
///
/// 绝不内置或自动连接任何服务器地址；仅提示 `--dart-define` 注入方式。
library;

import 'package:flutter/material.dart';

import 'package:zfvoice_client/core/runtime_config.dart';
import 'package:zfvoice_client/ui/placeholder_pages.dart';

class GuidePage extends StatelessWidget {
  const GuidePage({super.key, this.configError});

  /// 基址已注入但非法时的说明（例如非 https、含凭据或查询串）。
  final String? configError;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: SingleChildScrollView(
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
                  const PlaceholderBadge(label: '未配置控制平面'),
                  const SizedBox(height: 12),
                  Text(
                    '尚未配置控制平面基址，登录、服务器、频道、聊天、附件、'
                    '直播、语音与屏幕共享等业务界面暂不可用；'
                    '配置基址并重启后即可进入。',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                          height: 1.6,
                        ),
                  ),
                  const SizedBox(height: 20),
                  if (configError != null) ...<Widget>[
                    Text(
                      '已注入的基址无效：$configError',
                      style: Theme.of(context)
                          .textTheme
                          .bodyMedium
                          ?.copyWith(color: colors.error),
                    ),
                    const SizedBox(height: 12),
                  ],
                  Text(
                    '请在编译或运行时注入控制平面基址后重新启动：',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  const SizedBox(height: 8),
                  SelectableText(
                    'flutter run --dart-define='
                    '${RuntimeConfig.baseUrlDefineName}=${RuntimeConfig.baseUrlHint}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          color: colors.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '基址必须为 https（仅本机回环地址允许 http），'
                    '且不得包含凭据、查询串或片段。',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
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
