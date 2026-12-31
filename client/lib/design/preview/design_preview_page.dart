/// 组件库预览页（任务 12）：逐项查看自绘组件，便于回归视觉与交互。
library;

import 'package:material_ui/material_ui.dart';

import '../components/avatar.dart';
import '../components/basic.dart';
import '../components/message_bubble.dart';
import '../components/tiles.dart';
import '../components/window_bar.dart';
import '../theme.dart';
import '../tokens.dart';

/// 路由名；外壳或调试入口跳转至此。
const String designPreviewRoute = '/design-preview';

class DesignPreviewPage extends StatelessWidget {
  const DesignPreviewPage({super.key});

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Scaffold(
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(ZFSpacing.lg),
          children: <Widget>[
            const Text('设计系统预览', style: TextStyle(fontSize: ZFText.headline, fontWeight: FontWeight.w600)),
            const SizedBox(height: ZFSpacing.lg),
            _Section(title: '按钮', child: Wrap(
              spacing: ZFSpacing.sm,
              runSpacing: ZFSpacing.sm,
              children: <Widget>[
                ZFButton(label: '主要按钮', onPressed: () {}),
                ZFButton(label: '幽灵', variant: ZFButtonVariant.ghost, onPressed: () {}),
                ZFButton(label: '危险', variant: ZFButtonVariant.danger, onPressed: () {}),
                ZFButton(label: '次色', variant: ZFButtonVariant.subtle, onPressed: () {}),
                ZFButton(label: '禁用', enabled: false, onPressed: () {}),
              ],
            )),
            _Section(title: '输入框', child: Column(
              children: <Widget>[
                ZFTextField(label: '账号', hint: '请输入用户名'),
                const SizedBox(height: ZFSpacing.md),
                ZFTextField(label: '密码', hint: '请输入密码', obscure: true),
              ],
            )),
            _Section(title: '开关 / 徽章 / 电平', child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                ZFToggle(value: true, onChanged: (_) {}, label: '开关示例'),
                const SizedBox(height: ZFSpacing.md),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: ZFSpacing.sm,
                  children: <Widget>[
                    const ZFBadge(count: 3),
                    const ZFBadge(count: 120),
                    ZFChannelTile(name: '示例频道', onlineCount: 5, unreadCount: 2, live: true),
                  ],
                ),
                const SizedBox(height: ZFSpacing.md),
                const ZFMeter(level: 0.6),
              ],
            )),
            _Section(title: '滑杆', child: ZFSlider(value: 0.4, min: 0, max: 1, label: '音量', onChanged: (_) {})),
            _Section(title: '头像', child: Wrap(
              spacing: ZFSpacing.md,
              children: const <Widget>[
                ZFAvatar(name: '管理员', presence: ZFPresence.online, radius: 22),
                ZFAvatar(name: '访客', presence: ZFPresence.away, radius: 22),
                ZFAvatar(name: '主播', presence: ZFPresence.live, radius: 22),
                ZFAvatar(name: '离线', presence: ZFPresence.offline, radius: 22),
              ],
            )),
            _Section(title: '成员条目', child: Column(
              children: const <Widget>[
                ZFMemberTile(name: '管理员', roleLabel: '管理员', presence: ZFPresence.online),
                ZFMemberTile(name: '访客小明', muted: true, presence: ZFPresence.online),
              ],
            )),
            _Section(title: '聊天气泡', child: const Column(
              children: <Widget>[
                ZFMessageBubble(senderName: '小明', body: '有人在吗？', timestamp: '12:00'),
                ZFMessageBubble(senderName: '我', body: '收到，附件已发', timestamp: '12:01', own: true, hasAttachment: true, attachmentLabel: '录音.opus'),
              ],
            )),
            _Section(title: '骨架屏 / 空态', child: Column(
              children: <Widget>[
                const Row(children: <Widget>[ZFSkeleton(width: 80, height: 14), SizedBox(width: 12), ZFSkeleton(width: 160, height: 14)]),
                const SizedBox(height: ZFSpacing.md),
                ZFEmptyState(icon: Icons.headset_off, title: '暂无频道', subtitle: '登录后可看到全部可见频道'),
              ],
            )),
            _Section(title: '标题栏', child: ZFWindowBar(title: 'ZFVoice', onDrag: () {}, onMinimize: () {}, onClose: () {})),
            _Section(title: '种子色（FlClash 单种子色模型）', child: Wrap(
              spacing: ZFSpacing.lg,
              runSpacing: ZFSpacing.md,
              children: <Widget>[
                for (final ZFAccent seed in ZFAccent.values)
                  Column(
                    children: <Widget>[
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: seed.color,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(seed.label, style: const TextStyle(fontSize: ZFText.caption)),
                    ],
                  ),
              ],
            )),
            _Section(title: '配色风格（vivid / tinted / soft / monochrome）', child: Wrap(
              spacing: ZFSpacing.lg,
              runSpacing: ZFSpacing.md,
              children: <Widget>[
                for (final ZFColorStyle style in ZFColorStyle.values)
                  Builder(builder: (BuildContext context) {
                    final scheme = ZFTheme.prismScheme(ZFAccent.blue, Brightness.dark, style);
                    return Column(
                      children: <Widget>[
                        Container(
                          width: 56,
                          height: 36,
                          decoration: BoxDecoration(
                            color: scheme.primary,
                            borderRadius: BorderRadius.circular(ZFRadius.sm),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(style.label, style: const TextStyle(fontSize: ZFText.caption)),
                      ],
                    );
                  }),
              ],
            )),
            _Section(title: '色板', child: Wrap(
              spacing: ZFSpacing.sm,
              runSpacing: ZFSpacing.sm,
              children: <Widget>[
                _swatch('背景', p.background),
                _swatch('卡片', p.card),
                _swatch('主文字', p.textPrimary),
                _swatch('次文字', p.textSecondary),
                _swatch('在线', ZFColors.online),
                _swatch('离开', ZFColors.away),
                _swatch('错误', ZFColors.error),
                _swatch('直播', ZFColors.live),
              ],
            )),
          ],
        ),
      ),
    );
  }

  Widget _swatch(String label, Color color) => Column(
        children: <Widget>[
          Container(width: 44, height: 44, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(ZFRadius.sm), border: Border.all(color: Colors.white12))),
          const SizedBox(height: 4),
          Text(label, style: const TextStyle(fontSize: ZFText.caption)),
        ],
      );
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: ZFSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(title, style: const TextStyle(fontSize: ZFText.title, fontWeight: FontWeight.w600)),
          const SizedBox(height: ZFSpacing.md),
          child,
        ],
      ),
    );
  }
}
