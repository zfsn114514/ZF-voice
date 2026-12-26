/// 主界面外壳：宽屏侧栏 + 内容区，窄屏底部导航。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/features/servers/recent_servers_store.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/appearance_controller.dart';
import 'package:zfvoice_client/state/livestreams_controller.dart';
import 'package:zfvoice_client/state/profile_controller.dart';
import 'package:zfvoice_client/state/servers_controller.dart';
import 'package:zfvoice_client/ui/help_page.dart';
import 'package:zfvoice_client/ui/livestreams_page.dart';
import 'package:zfvoice_client/ui/profile_page.dart';
import 'package:zfvoice_client/ui/servers_page.dart';

/// 宽屏与窄屏的分界宽度。
const double kWideLayoutBreakpoint = 900;

class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.session,
    this.appearance,
    this.recentServersStore,
  });

  final AppSessionController session;
  final AppearanceController? appearance;

  /// 最近访问服务器的存储；测试可注入内存实现。
  final RecentServersStore? recentServersStore;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  late final ServersController _servers = ServersController(widget.session);
  late final LivestreamsController _livestreams =
      LivestreamsController(widget.session);
  late final ProfileController _profile = ProfileController(widget.session);
  late final RecentServersController _recent = RecentServersController(
    widget.recentServersStore ?? FileRecentServersStore(),
  );

  int _index = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_servers.load());
    unawaited(_livestreams.load());
    unawaited(_profile.load());
    unawaited(_recent.load());
  }

  @override
  void dispose() {
    _servers.dispose();
    _livestreams.dispose();
    _profile.dispose();
    _recent.dispose();
    super.dispose();
  }

  /// 退出登录前二次确认，避免误触清空本机会话。
  Future<void> _confirmLogout() async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('退出登录'),
        content: const Text('退出后将清除本机会话，需要重新登录才能继续使用。'),
        actions: <Widget>[
          TextButton(
            key: const Key('logout-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('logout-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.session.logout();
    }
  }

  @override
  Widget build(BuildContext context) {
    final List<Widget> pages = <Widget>[
      ServersPage(
        session: widget.session,
        controller: _servers,
        recent: _recent,
      ),
      LivestreamsPage(session: widget.session, controller: _livestreams),
      ProfilePage(
        session: widget.session,
        controller: _profile,
        appearance: widget.appearance,
      ),
    ];
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool wide = constraints.maxWidth >= kWideLayoutBreakpoint;
        return Scaffold(
          appBar: AppBar(
            title: const Text('ZFVoice'),
            actions: <Widget>[
              IconButton(
                key: const Key('help-button'),
                tooltip: '帮助',
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) => const HelpPage(),
                  ),
                ),
                icon: const Icon(Icons.help_outline),
              ),
              TextButton.icon(
                key: const Key('logout-button'),
                onPressed: () => unawaited(_confirmLogout()),
                icon: const Icon(Icons.logout),
                label: const Text('退出登录'),
              ),
            ],
          ),
          body: wide
              ? Row(
                  children: <Widget>[
                    NavigationRail(
                      selectedIndex: _index,
                      onDestinationSelected: (int value) =>
                          setState(() => _index = value),
                      labelType: NavigationRailLabelType.all,
                      destinations: const <NavigationRailDestination>[
                        NavigationRailDestination(
                          icon: Icon(Icons.dns_outlined),
                          selectedIcon: Icon(Icons.dns),
                          label: Text('服务器'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.live_tv_outlined),
                          selectedIcon: Icon(Icons.live_tv),
                          label: Text('直播'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.person_outline),
                          selectedIcon: Icon(Icons.person),
                          label: Text('资料'),
                        ),
                      ],
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(child: pages[_index]),
                  ],
                )
              : pages[_index],
          bottomNavigationBar: wide
              ? null
              : NavigationBar(
                  selectedIndex: _index,
                  onDestinationSelected: (int value) =>
                      setState(() => _index = value),
                  destinations: const <NavigationDestination>[
                    NavigationDestination(
                      icon: Icon(Icons.dns_outlined),
                      selectedIcon: Icon(Icons.dns),
                      label: '服务器',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.live_tv_outlined),
                      selectedIcon: Icon(Icons.live_tv),
                      label: '直播',
                    ),
                    NavigationDestination(
                      icon: Icon(Icons.person_outline),
                      selectedIcon: Icon(Icons.person),
                      label: '资料',
                    ),
                  ],
                ),
        );
      },
    );
  }
}
