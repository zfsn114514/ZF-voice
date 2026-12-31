/// 应用外壳（spec 2.6.3 / FR-01 / AC-02 / AC-03 / 任务 13）—— 照搬 FlClash 风格。
///
/// - 免登录墙：始终进入主界面；未登录为灰态 + 登录入口；
/// - 桌面宽屏（≥900）：左侧 prism NavigationSidebar（图标+标签，可收起）+ 内容页（页头 + 正文）；
/// - 窄屏：底部 prism NavigationBar（5 个目的地：频道 / 房间 / 聊天 / 直播 / 我的）；
/// - 自绘标题栏负责拖动 / 最小化 / 关闭；
/// - 同步失败横幅 + 同步状态面板（上次同步时间 / 待重试条数 / 手动重试）。
library;

import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';
import 'package:prism_ui/prism_ui.dart' as p;

import '../core/errors.dart';
import '../design/components/basic.dart';
import '../design/components/panel.dart';
import '../design/components/tiles.dart';
import '../design/components/window_bar.dart';
import '../design/prism_glyphs.dart';
import '../design/theme.dart';
import '../design/tokens.dart';
import '../features/auth/auth_controller.dart';
import '../features/auth/auth_models.dart';
import '../features/bootstrap/bootstrap_controller.dart';
import '../features/channels/channel_models.dart';
import '../features/channels/channels_api.dart';
import '../features/channels/channels_controller.dart';
import '../features/chat/chat_view.dart';
import '../features/room/room_controller.dart';
import '../features/room/room_panel.dart';

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.auth,
    required this.channels,
    this.bootstrap,
    this.channelsController,
    this.roomController,
    this.livePane,
    this.profilePane,
    this.onOpenProfile,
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
  final ChannelsController? channelsController;
  final RoomController? roomController;
  final Widget? livePane;
  final Widget? profilePane;
  final VoidCallback? onOpenProfile;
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
  bool _sidebarExpanded = true;
  bool _searchOpen = false;
  String? _selectedChannelId;

  /// 5 个目的地：频道 / 房间 / 聊天 / 直播 / 我的（图标取自 FlClash 的 Glyph 集）。
  static const List<p.NavigationDestination> _destinations = <p.NavigationDestination>[
    p.NavigationDestination(glyph: ZFPrismGlyphs.dashboard, label: '频道'),
    p.NavigationDestination(glyph: ZFPrismGlyphs.proxies, label: '房间'),
    p.NavigationDestination(glyph: ZFPrismGlyphs.requests, label: '聊天'),
    p.NavigationDestination(glyph: ZFPrismGlyphs.camera, label: '直播'),
    p.NavigationDestination(glyph: ZFPrismGlyphs.account, label: '我的'),
  ];

  void _selectTab(int index) {
    setState(() => _tab = index);
    final RoomController? room = widget.roomController;
    if (room != null) {
      room.chat.markActiveChannel(index == 2 ? room.activeChannelId : null);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.auth,
      builder: (BuildContext context, _) {
        final bool authed = widget.auth.isAuthenticated;
        return p.Surface.transparent(
          // 透明 Material 祖先：旧组件里的 InkWell / IconButton / TextField 仍可用，
          // 同时不挡下面的视频背景层。
          child: Material(
            type: MaterialType.transparency,
            child: SafeArea(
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
                      if (widget.onOpenProfile != null)
                        IconButton(
                          tooltip: '我的 / 设置',
                          onPressed: widget.onOpenProfile,
                          icon: const Icon(Icons.person_outline, size: 16),
                        ),
                      _AuthStatusButton(auth: widget.auth, onLoginEntry: widget.onLoginEntry),
                    ],
                  ),
                  if (widget.bootstrap != null && widget.bootstrap!.hasError)
                    _SyncBanner(bootstrap: widget.bootstrap!),
                  Expanded(
                    child: LayoutBuilder(
                      builder: (BuildContext context, BoxConstraints constraints) {
                        final bool wide = constraints.maxWidth >= 900;
                        return wide ? _wideLayout(authed) : _mobileLayout(authed);
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _wideLayout(bool authed) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        p.NavigationSidebar(
          destinations: _destinations,
          selectedIndex: _tab,
          expanded: _sidebarExpanded,
          onSelected: _selectTab,
          onToggle: () => setState(() => _sidebarExpanded = !_sidebarExpanded),
        ),
        Expanded(child: _pageBody(authed)),
      ],
    );
  }

  Widget _mobileLayout(bool authed) {
    return Column(
      children: <Widget>[
        Expanded(child: _pageBody(authed)),
        p.NavigationBar(
          destinations: _destinations,
          selectedIndex: _tab,
          onDestinationSelected: _selectTab,
        ),
      ],
    );
  }

  Widget _pageBody(bool authed) {
    return switch (_tab) {
      0 => _channelsPage(authed),
      1 => _roomPage(),
      2 => _chatPage(),
      3 => _livePage(),
      _ => _profilePage(),
    };
  }

  Widget _pageHeader(String title, {List<Widget> trailing = const <Widget>[]}) {
    final ZFPalette palette = ZFPaletteExtension.of(context).palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(ZFSpacing.xl, ZFSpacing.lg, ZFSpacing.xl, ZFSpacing.sm),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: ZFText.headline,
                fontWeight: FontWeight.w700,
                color: palette.textPrimary,
              ),
            ),
          ),
          ...trailing,
        ],
      ),
    );
  }

  Widget _channelsPage(bool authed) {
    final ZFPalette palette = ZFPaletteExtension.of(context).palette;
    final List<ChannelSummary> channels = _visibleChannels();
    final ChannelsController? controller = widget.channelsController;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _pageHeader(
          '频道',
          trailing: <Widget>[
            if (controller != null) ...<Widget>[
              IconButton(
                tooltip: '搜索',
                onPressed: () => setState(() => _searchOpen = !_searchOpen),
                icon: Icon(Icons.search, size: 18, color: palette.textSecondary),
              ),
              IconButton(
                tooltip: '创建频道',
                onPressed: authed ? () => _openCreateChannel() : widget.onLoginEntry,
                icon: Icon(Icons.add, size: 18, color: palette.textSecondary),
              ),
            ],
          ],
        ),
        if (controller != null && _searchOpen)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.xl, vertical: ZFSpacing.xs),
            child: ZFTextField(
              hint: '搜索频道',
              prefixIcon: Icons.search,
              onSubmitted: controller.setQuery,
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
                  padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.lg, vertical: ZFSpacing.xs),
                  itemCount: channels.length,
                  itemBuilder: (BuildContext context, int index) {
                    final ChannelSummary channel = channels[index];
                    final bool canManage = _canManage(channel);
                    return ZFChannelTile(
                      name: channel.name,
                      onlineCount: channel.onlineCount,
                      needPassword: channel.needPassword,
                      selected: _selectedChannelId == channel.id,
                      enabled: authed,
                      live: false,
                      onTap: () => _onChannelTap(channel, authed),
                      trailing: canManage
                          ? _ChannelMenu(
                              channel: channel,
                              onRename: () => _openRenameChannel(channel),
                              onDelete: () => _openDeleteChannel(channel),
                            )
                          : null,
                    );
                  },
                ),
        ),
      ],
    );
  }

  List<ChannelSummary> _visibleChannels() {
    final ChannelsController? controller = widget.channelsController;
    if (controller != null) {
      final List<ChannelSummary> fromController = controller.visibleChannels;
      if (fromController.isNotEmpty) return fromController;
    }
    return widget.bootstrap != null ? widget.bootstrap!.channels : widget.channels;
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

  bool _canManage(ChannelSummary channel) {
    final AuthUser? user = widget.auth.user;
    if (user == null) return false;
    return user.role == AuthRole.admin || user.id == channel.ownerId;
  }

  Future<void> _openRenameChannel(ChannelSummary channel) async {
    final ChannelsController? controller = widget.channelsController;
    if (controller == null) return;
    final TextEditingController nameCtl = TextEditingController(text: channel.name);
    final TextEditingController descrCtl = TextEditingController(text: channel.descr);
    final TextEditingController pwdCtl = TextEditingController();
    String? message;

    await showZFSheet<void>(
      context: context,
      title: '编辑频道',
      builder: (BuildContext sheetContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              ZFTextField(controller: nameCtl, label: '名称', hint: '频道名称'),
              const SizedBox(height: ZFSpacing.sm),
              ZFTextField(controller: descrCtl, label: '简介', hint: '一句话简介（可选）'),
              const SizedBox(height: ZFSpacing.sm),
              ZFTextField(controller: pwdCtl, label: '口令', hint: '留空则不修改口令', obscure: true),
              if (message != null) ...<Widget>[
                const SizedBox(height: ZFSpacing.sm),
                Text(message!, style: TextStyle(color: ZFColors.error, fontSize: ZFText.caption)),
              ],
              const SizedBox(height: ZFSpacing.md),
              ZFButton(
                label: '保存',
                onPressed: () async {
                  try {
                    await controller.renameChannel(
                      token: widget.auth.token,
                      id: channel.id,
                      name: nameCtl.text.trim(),
                      descr: descrCtl.text.trim(),
                      password: pwdCtl.text.isEmpty ? null : pwdCtl.text,
                    );
                    if (sheetContext.mounted) Navigator.of(sheetContext).pop();
                  } on ApiFailure catch (e) {
                    setState(() => message = e.safeMessage);
                  }
                },
              ),
            ],
          );
        },
      ),
    );

    nameCtl.dispose();
    descrCtl.dispose();
    pwdCtl.dispose();
  }

  Future<void> _openDeleteChannel(ChannelSummary channel) async {
    final ChannelsController? controller = widget.channelsController;
    if (controller == null) return;
    String? message;

    final bool? confirmed = await showZFSheet<bool>(
      context: context,
      title: '删除频道',
      builder: (BuildContext sheetContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text('确定删除「${channel.name}」吗？该操作不可恢复。',
                  style: const TextStyle(fontSize: ZFText.bodySm)),
              if (message != null) ...<Widget>[
                const SizedBox(height: ZFSpacing.sm),
                Text(message!, style: TextStyle(color: ZFColors.error, fontSize: ZFText.caption)),
              ],
              const SizedBox(height: ZFSpacing.md),
              Row(
                children: <Widget>[
                  Expanded(
                    child: ZFButton(
                      label: '取消',
                      variant: ZFButtonVariant.subtle,
                      onPressed: () => Navigator.of(sheetContext).pop(false),
                    ),
                  ),
                  const SizedBox(width: ZFSpacing.sm),
                  Expanded(
                    child: ZFButton(
                      label: '删除',
                      variant: ZFButtonVariant.danger,
                      onPressed: () async {
                        try {
                          await controller.removeChannel(
                            token: widget.auth.token,
                            id: channel.id,
                          );
                          if (sheetContext.mounted) Navigator.of(sheetContext).pop(true);
                        } on ApiFailure catch (e) {
                          setState(() => message = e.safeMessage);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );

    if (confirmed == true && _selectedChannelId == channel.id) {
      setState(() => _selectedChannelId = null);
    }
  }

  Future<void> _openCreateChannel() async {
    final ChannelsController? controller = widget.channelsController;
    if (controller == null) return;
    final TextEditingController nameCtl = TextEditingController();
    final TextEditingController descrCtl = TextEditingController();
    final TextEditingController hostCtl = TextEditingController();
    final TextEditingController portCtl = TextEditingController();
    final TextEditingController pwdCtl = TextEditingController();
    String visibility = 'public';
    String backend = 'cloudflare';
    bool tls = true;
    String? testMessage;
    bool testing = false;

    await showZFSheet<void>(
      context: context,
      title: '创建频道',
      builder: (BuildContext sheetContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              ZFTextField(controller: nameCtl, label: '名称', hint: '频道名称'),
              const SizedBox(height: ZFSpacing.sm),
              ZFTextField(controller: descrCtl, label: '简介', hint: '一句话简介（可选）'),
              const SizedBox(height: ZFSpacing.sm),
              _ChoiceRow(
                options: const <String, String>{'public': '公开', 'private': '私有'},
                value: visibility,
                onChanged: (String v) => setState(() => visibility = v),
              ),
              const SizedBox(height: ZFSpacing.sm),
              _ChoiceRow(
                options: const <String, String>{'cloudflare': '云端', 'self_hosted': '自建后端'},
                value: backend,
                onChanged: (String v) => setState(() => backend = v),
              ),
              if (visibility == 'private') ...<Widget>[
                const SizedBox(height: ZFSpacing.sm),
                ZFTextField(controller: pwdCtl, label: '口令', hint: '私有频道口令（可选）', obscure: true),
              ],
              if (backend == 'self_hosted') ...<Widget>[
                const SizedBox(height: ZFSpacing.sm),
                Row(children: <Widget>[
                  Expanded(child: ZFTextField(controller: hostCtl, label: '主机', hint: 'host 或 IP')),
                  const SizedBox(width: ZFSpacing.sm),
                  SizedBox(width: 110, child: ZFTextField(controller: portCtl, label: '端口', hint: '端口')),
                ]),
                const SizedBox(height: ZFSpacing.sm),
                ZFToggle(label: 'TLS', value: tls, onChanged: (bool v) => setState(() => tls = v)),
                const SizedBox(height: ZFSpacing.sm),
                ZFButton(
                  label: testing ? '探测中…' : '测试连通性',
                  variant: ZFButtonVariant.subtle,
                  onPressed: testing
                      ? null
                      : () async {
                          setState(() => testing = true);
                          try {
                            final ServerTestResult r = await controller.testServer(
                              token: widget.auth.token,
                              host: hostCtl.text.trim(),
                              port: int.tryParse(portCtl.text.trim()),
                              tls: tls,
                            );
                            setState(() => testMessage = r.message);
                          } on ApiFailure catch (e) {
                            setState(() => testMessage = e.safeMessage);
                          } finally {
                            setState(() => testing = false);
                          }
                        },
                ),
              ],
              if (testMessage != null) ...<Widget>[
                const SizedBox(height: ZFSpacing.sm),
                Text(testMessage!, style: TextStyle(color: ZFColors.error, fontSize: ZFText.caption)),
              ],
              const SizedBox(height: ZFSpacing.md),
              ZFButton(
                label: '创建',
                onPressed: () async {
                  try {
                    await controller.createChannel(
                      token: widget.auth.token,
                      name: nameCtl.text.trim(),
                      descr: descrCtl.text.trim(),
                      visibility: visibility,
                      password: pwdCtl.text.isEmpty ? null : pwdCtl.text,
                      backend: backend,
                      host: backend == 'self_hosted' ? hostCtl.text.trim() : null,
                      port: int.tryParse(portCtl.text.trim()),
                      tls: tls,
                    );
                    if (sheetContext.mounted) Navigator.of(sheetContext).pop();
                  } on ApiFailure catch (e) {
                    setState(() => testMessage = e.safeMessage);
                  }
                },
              ),
            ],
          );
        },
      ),
    );

    nameCtl.dispose();
    descrCtl.dispose();
    hostCtl.dispose();
    portCtl.dispose();
    pwdCtl.dispose();
  }

  Widget _roomPage() {
    final RoomController? room = widget.roomController;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _pageHeader('房间'),
        Expanded(
          child: room != null
              ? RoomPanel(room: room)
              : _panePlaceholder(Icons.headset_mic, '进入房间后在这里说话、听声、看共享'),
        ),
      ],
    );
  }

  Widget _chatPage() {
    final RoomController? room = widget.roomController;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _pageHeader('聊天'),
        Expanded(
          child: room != null
              ? ChatView(room: room, auth: widget.auth)
              : _panePlaceholder(Icons.chat_bubble_outline, '进入房间后在这里聊天'),
        ),
      ],
    );
  }

  Widget _livePage() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _pageHeader('直播'),
        Expanded(
          child: widget.livePane ?? _panePlaceholder(Icons.video_call_outlined, '直播'),
        ),
      ],
    );
  }

  Widget _profilePage() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _pageHeader('我的'),
        Expanded(
          child: widget.profilePane ?? _panePlaceholder(Icons.person_outline, '我的'),
        ),
      ],
    );
  }

  Widget _panePlaceholder(IconData icon, String text) {
    final ZFPalette palette = ZFPaletteExtension.of(context).palette;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 40, color: palette.textSecondary),
          const SizedBox(height: ZFSpacing.md),
          Text(text, style: TextStyle(color: palette.textSecondary, fontSize: ZFText.bodySm)),
        ],
      ),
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
    final ZFPalette palette = ZFPaletteExtension.of(context).palette;
    return Container(
      margin: const EdgeInsets.fromLTRB(ZFSpacing.md, ZFSpacing.sm, ZFSpacing.md, 0),
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md, vertical: ZFSpacing.sm),
      decoration: BoxDecoration(
        color: palette.card,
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
              style: TextStyle(color: palette.textPrimary, fontSize: ZFText.bodySm),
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
    final ZFPalette palette = ZFPaletteExtension.of(context).palette;
    final DateTime? last = bootstrap.lastSyncedAt;
    final String label = bootstrap.pendingRetries > 0
        ? '待重试 ${bootstrap.pendingRetries}'
        : last == null
            ? '未同步'
            : '已同步 ${_format(last)}';
    final Color color = bootstrap.hasError ? ZFColors.error : palette.textSecondary;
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
    final ZFPalette palette = ZFPaletteExtension.of(context).palette;
    return Row(
      children: <Widget>[
        Text(label, style: TextStyle(color: palette.textSecondary, fontSize: ZFText.bodySm)),
        const Spacer(),
        Text(value, style: TextStyle(color: palette.textPrimary, fontSize: ZFText.bodySm)),
      ],
    );
  }
}

/// 频道条目管理菜单：重命名 / 删除（仅创建者或管理员可见）。
class _ChannelMenu extends StatelessWidget {
  const _ChannelMenu({
    required this.channel,
    required this.onRename,
    required this.onDelete,
  });

  final ChannelSummary channel;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      padding: EdgeInsets.zero,
      icon: Icon(Icons.more_horiz, size: 16, color: ZFPaletteExtension.of(context).palette.textSecondary),
      onSelected: (String value) {
        if (value == 'rename') onRename();
        if (value == 'delete') onDelete();
      },
      itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
        const PopupMenuItem<String>(value: 'rename', child: Text('重命名 / 设置')),
        const PopupMenuItem<String>(value: 'delete', child: Text('删除')),
      ],
    );
  }
}

class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({required this.options, required this.value, required this.onChanged});

  final Map<String, String> options;
  final String value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final ZFPalette palette = ZFPaletteExtension.of(context).palette;
    return Row(
      children: <Widget>[
        for (final MapEntry<String, String> entry in options.entries)
          Padding(
            padding: const EdgeInsets.only(right: ZFSpacing.sm),
            child: ChoiceChip(
              label: Text(entry.value),
              selected: value == entry.key,
              onSelected: (_) => onChanged(entry.key),
              labelStyle: TextStyle(fontSize: ZFText.caption, color: palette.textPrimary),
            ),
          ),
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
    final ZFPalette palette = ZFPaletteExtension.of(context).palette;
    if (auth.isAuthenticated) {
      final String name = auth.user?.displayName ?? auth.user?.username ?? '';
      return Row(
        children: <Widget>[
          CircleAvatar(
            radius: 12,
            backgroundColor: palette.overlay,
            child: Text(name.isEmpty ? '?' : name.characters.first, style: const TextStyle(fontSize: 11)),
          ),
          const SizedBox(width: ZFSpacing.sm),
          Text(name, style: TextStyle(fontSize: ZFText.bodySm, color: palette.textPrimary)),
        ],
      );
    }
    return ZFButton(label: '登录', variant: ZFButtonVariant.subtle, onPressed: onLoginEntry);
  }
}
