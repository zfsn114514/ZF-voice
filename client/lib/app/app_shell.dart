/// 应用外壳（spec 2.6.3 / FR-01 / AC-02 / AC-03 / 任务 13）。
///
/// - 免登录墙：始终进入主界面；未登录为灰态 + 登录入口；
/// - 宽屏三段式：240 频道栏 ｜ 主区 ｜ 320 聊天；窄屏底部 4 Tab；
/// - 自绘标题栏负责拖动 / 最小化 / 关闭；
/// - 同步失败横幅 + 同步状态面板（上次同步时间 / 待重试条数 / 手动重试）。
library;

import 'dart:async' show unawaited;

import 'package:flutter/material.dart';

import '../design/components/basic.dart';
import '../design/components/panel.dart';
import '../design/components/tiles.dart';
import '../design/components/window_bar.dart';
import '../design/theme.dart';
import '../design/tokens.dart';
import '../features/auth/auth_controller.dart';
import '../features/bootstrap/bootstrap_controller.dart';
import '../features/channels/channel_models.dart';

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.auth,
    required this.channels,
    this.bootstrap,
    this.onChannelTap,
    this.onOpenPreview,
    this.onDrag,
    this.onMinimize,
    this.onClose,
    this.onLoginEntry,
    this.trailing = const <Widget>[],
  });

  final AuthController auth;
  final List<ChannelSummary> channels;
  final BootstrapController? bootstrap;
  final ValueChanged<ChannelSummary>? onChannelTap;
  final VoidCallback? onOpenPreview;
  final VoidCallback? onDrag;
  final VoidCallback? onMinimize;
  final VoidCallback? onClose;
  final VoidCallback? onLoginEntry;
  final List<Widget> trailing;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  int _tab = 0;
  String? _selectedChannelId;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return ListenableBuilder(
      listenable: widget.auth,
      builder: (BuildContext context, _) {
        final bool authed = widget.auth.isAuthenticated;
        return Scaffold(
          backgroundColor: p.background,
          body: SafeArea(
            child: Column(
              children: <Widget>[
                ZFWindowBar(
                  title: 'ZFVoice',
                  onDrag: widget.onDrag,
                  onMinimize: widget.onMinimize,
                  onClose: widget.onClose,
                  trailing: <Widget>[
                    if (widget.onOpenPreview != null)
                      IconButton(
                        tooltip: '组件预览',
                        onPressed: widget.onOpenPreview,
                        icon: const Icon(Icons.palette_outlined, size: 16),
                      ),
                    if (widget.bootstrap != null)
                      _SyncStatusChip(bootstrap: widget.bootstrap!, onTap: _openSyncSheet),
                    ...widget.trailing,
                    _AuthStatusButton(auth: widget.auth, onLoginEntry: widget.onLoginEntry),
                  ],
                ),
                if (widget.bootstrap != null && widget.bootstrap!.hasError)
                  _SyncBanner(bootstrap: widget.bootstrap!),
                Expanded(
                  child: LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints constraints) {
                      final bool wide = constraints.maxWidth >= 900;
                      if (wide) return _wideLayout(p, authed);
                      return _mobileLayout(p, authed);
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _wideLayout(ZFPalette p, bool authed) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SizedBox(width: 240, child: _channelSidebar(p, authed)),
        const VerticalDivider(width: 1),
        Expanded(child: _mainPane(p)),
        const VerticalDivider(width: 1),
        SizedBox(width: 320, child: _chatPane(p)),
      ],
    );
  }

  Widget _mobileLayout(ZFPalette p, bool authed) {
    return Column(
      children: <Widget>[
        Expanded(
          child: switch (_tab) {
            0 => _channelSidebar(p, authed),
            1 => _roomPane(p),
            2 => _chatPane(p),
            _ => _profilePane(p),
          },
        ),
        _bottomNav(p),
      ],
    );
  }

  Widget _channelSidebar(ZFPalette p, bool authed) {
    final List<ChannelSummary> channels =
        widget.bootstrap != null ? widget.bootstrap!.channels : widget.channels;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.all(ZFSpacing.md),
          child: Row(
            children: <Widget>[
              const Text('频道', style: TextStyle(fontSize: ZFText.title, fontWeight: FontWeight.w600)),
              const Spacer(),
              Icon(Icons.search, size: 18, color: p.textSecondary),
            ],
          ),
        ),
        Expanded(
          child: channels.isEmpty
              ? ZFEmptyState(
                  icon: Icons.headset_off,
                  title: '暂无频道',
                  subtitle: authed ? '稍后刷新重试' : '登录后可看到全部可见频道',
                )
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.sm),
                  itemCount: channels.length,
                  itemBuilder: (BuildContext context, int index) {
                    final ChannelSummary channel = channels[index];
                    return ZFChannelTile(
                      name: channel.name,
                      onlineCount: channel.onlineCount,
                      needPassword: channel.needPassword,
                      selected: _selectedChannelId == channel.id,
                      enabled: authed,
                      live: false,
                      onTap: () => _onChannelTap(channel, authed),
                    );
                  },
                ),
        ),
      ],
    );
  }

  void _onChannelTap(ChannelSummary channel, bool authed) {
    if (!authed) {
      // AC-03：未登录点击灰态频道 → 弹登录面板，不发起连接。
      widget.onLoginEntry?.call();
      return;
    }
    setState(() => _selectedChannelId = channel.id);
    widget.onChannelTap?.call(channel);
  }

  Widget _mainPane(ZFPalette p) => _panePlaceholder(p, Icons.headset_mic, '进入房间后在这里说话、听声、看共享');
  Widget _roomPane(ZFPalette p) => _panePlaceholder(p, Icons.room, '房间');
  Widget _chatPane(ZFPalette p) => _panePlaceholder(p, Icons.chat_bubble_outline, '聊天');
  Widget _profilePane(ZFPalette p) => _panePlaceholder(p, Icons.person_outline, '我的');

  Widget _panePlaceholder(ZFPalette p, IconData icon, String text) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 40, color: p.textSecondary),
            const SizedBox(height: ZFSpacing.md),
            Text(text, style: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm)),
          ],
        ),
      );

  Widget _bottomNav(ZFPalette p) {
    final List<(IconData, String)> items = const <(IconData, String)>[
      (Icons.headset, '频道'),
      (Icons.room, '房间'),
      (Icons.chat_bubble_outline, '聊天'),
      (Icons.person_outline, '我的'),
    ];
    final List<Widget> children = <Widget>[];
    for (int i = 0; i < items.length; i++) {
      final (IconData icon, String label) = items[i];
      children.add(Expanded(
        child: InkWell(
          onTap: () => setState(() => _tab = i),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: ZFSpacing.sm),
            child: Column(
              children: <Widget>[
                Icon(icon, size: 20, color: _tab == i ? p.textPrimary : p.textSecondary),
                const SizedBox(height: 2),
                Text(label, style: TextStyle(fontSize: 10, color: _tab == i ? p.textPrimary : p.textSecondary)),
              ],
            ),
          ),
        ),
      ));
    }
    return Container(
      decoration: BoxDecoration(
        color: p.card,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: SafeArea(top: false, child: Row(children: children)),
    );
  }

  void _openSyncSheet() {
    final BootstrapController? bootstrap = widget.bootstrap;
    if (bootstrap == null) return;
    unawaited(showZFSheet<void>(
      context: context,
      title: '同步状态',
      builder: (BuildContext sheetContext) => _SyncStatusBody(bootstrap: bootstrap),
    ));
  }
}

/// 同步失败横幅：保留本地缓存渲染，提供手动重试入口。
class _SyncBanner extends StatelessWidget {
  const _SyncBanner({required this.bootstrap});

  final BootstrapController bootstrap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Container(
      margin: const EdgeInsets.fromLTRB(ZFSpacing.md, ZFSpacing.sm, ZFSpacing.md, 0),
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md, vertical: ZFSpacing.sm),
      decoration: BoxDecoration(
        color: p.card,
        borderRadius: BorderRadius.circular(ZFRadius.md),
        border: Border.all(color: ZFColors.error),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.cloud_off, size: 16, color: ZFColors.error),
          const SizedBox(width: ZFSpacing.sm),
          Expanded(
            child: Text(
              '同步暂不可用，将使用本地缓存',
              style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm),
            ),
          ),
          ZFButton(label: '重试', variant: ZFButtonVariant.subtle, onPressed: bootstrap.retryNow),
        ],
      ),
    );
  }
}

/// 标题栏同步状态芯片：展示上次同步时间或待重试条数。
class _SyncStatusChip extends StatelessWidget {
  const _SyncStatusChip({required this.bootstrap, this.onTap});

  final BootstrapController bootstrap;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final DateTime? last = bootstrap.lastSyncedAt;
    final String label = bootstrap.pendingRetries > 0
        ? '待重试 ${bootstrap.pendingRetries}'
        : last == null
            ? '未同步'
            : '已同步 ${_format(last)}';
    final Color color = bootstrap.hasError ? ZFColors.error : p.textSecondary;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(ZFRadius.sm),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.sm, vertical: ZFSpacing.xs),
        child: Row(
          children: <Widget>[
            Icon(Icons.sync, size: 14, color: color),
            const SizedBox(width: 4),
            Text(label, style: TextStyle(fontSize: 11, color: color)),
          ],
        ),
      ),
    );
  }

  static String _format(DateTime utc) {
    final DateTime local = utc.toLocal();
    final String hh = local.hour.toString().padLeft(2, '0');
    final String mm = local.minute.toString().padLeft(2, '0');
    final String ss = local.second.toString().padLeft(2, '0');
    return '$hh:$mm:$ss';
  }
}

/// 同步状态面板内容：上次同步时间、待重试条数、手动重试。
class _SyncStatusBody extends StatelessWidget {
  const _SyncStatusBody({required this.bootstrap});

  final BootstrapController bootstrap;

  @override
  Widget build(BuildContext context) {
    final DateTime? last = bootstrap.lastSyncedAt;
    return ListenableBuilder(
      listenable: bootstrap,
      builder: (BuildContext context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _Row(label: '上次同步', value: last == null ? '尚未同步' : _SyncStatusChip._format(last)),
          const SizedBox(height: ZFSpacing.sm),
          _Row(label: '待重试条数', value: '${bootstrap.pendingRetries}'),
          if (bootstrap.errorText != null) ...<Widget>[
            const SizedBox(height: ZFSpacing.sm),
            Text(
              bootstrap.errorText!,
              style: TextStyle(color: ZFColors.error, fontSize: ZFText.bodySm),
            ),
          ],
          const SizedBox(height: ZFSpacing.md),
          ZFButton(
            label: '立即重试',
            onPressed: bootstrap.retryNow,
          ),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Row(
      children: <Widget>[
        Text(label, style: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm)),
        const Spacer(),
        Text(value, style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm)),
      ],
    );
  }
}

class _AuthStatusButton extends StatelessWidget {
  const _AuthStatusButton({required this.auth, this.onLoginEntry});

  final AuthController auth;
  final VoidCallback? onLoginEntry;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    if (auth.isAuthenticated) {
      final String name = auth.user?.displayName ?? auth.user?.username ?? '';
      return Row(
        children: <Widget>[
          CircleAvatar(
            radius: 12,
            backgroundColor: p.overlay,
            child: Text(name.isEmpty ? '?' : name.characters.first, style: const TextStyle(fontSize: 11)),
          ),
          const SizedBox(width: ZFSpacing.sm),
          Text(name, style: TextStyle(fontSize: ZFText.bodySm, color: p.textPrimary)),
        ],
      );
    }
    return ZFButton(label: '登录', variant: ZFButtonVariant.subtle, onPressed: onLoginEntry);
  }
}
