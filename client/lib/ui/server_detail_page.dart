/// 服务器详情：频道列表、创建频道与主机注册说明。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/channels_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';
import 'package:zfvoice_client/ui/channel_page.dart';
import 'package:zfvoice_client/ui/channel_settings_page.dart';
import 'package:zfvoice_client/ui/server_members_page.dart';
import 'package:zfvoice_client/ui/widgets/async_section.dart';

class ServerDetailPage extends StatefulWidget {
  const ServerDetailPage({
    super.key,
    required this.session,
    required this.serverId,
    required this.serverName,
  });

  final AppSessionController session;
  final String serverId;
  final String serverName;

  @override
  State<ServerDetailPage> createState() => _ServerDetailPageState();
}

class _ServerDetailPageState extends State<ServerDetailPage> {
  late final ChannelsController _controller =
      ChannelsController(widget.session);

  @override
  void initState() {
    super.initState();
    unawaited(_controller.load(widget.serverId));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _createChannel() async {
    final TextEditingController name = TextEditingController();
    final TextEditingController topic = TextEditingController();
    final TextEditingController password = TextEditingController();
    ChannelVisibility visibility = ChannelVisibility.public;
    final Channel? created = await showDialog<Channel>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) => AlertDialog(
          title: const Text('创建频道'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  key: const Key('channel-name'),
                  controller: name,
                  decoration: const InputDecoration(labelText: '名称（1..64）'),
                ),
                TextField(
                  key: const Key('channel-topic'),
                  controller: topic,
                  decoration: const InputDecoration(labelText: '主题（可选，≤280）'),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<ChannelVisibility>(
                  key: const Key('channel-visibility'),
                  value: visibility,
                  decoration: const InputDecoration(labelText: '可见性'),
                  items: const <DropdownMenuItem<ChannelVisibility>>[
                    DropdownMenuItem<ChannelVisibility>(
                      value: ChannelVisibility.public,
                      child: Text('公开'),
                    ),
                    DropdownMenuItem<ChannelVisibility>(
                      value: ChannelVisibility.private,
                      child: Text('私有（白名单）'),
                    ),
                  ],
                  onChanged: (ChannelVisibility? value) {
                    if (value != null) {
                      setState(() => visibility = value);
                    }
                  },
                ),
                TextField(
                  key: const Key('channel-password'),
                  controller: password,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: '频道密码（可选，8..128）',
                  ),
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('channel-create-confirm'),
              onPressed: () async {
                final Channel? result = await _controller.create(
                  serverId: widget.serverId,
                  name: name.text.trim(),
                  topic: topic.text.trim(),
                  visibility: visibility,
                  password: password.text,
                  whitelistEnabled: visibility == ChannelVisibility.private,
                );
                if (dialogContext.mounted) {
                  Navigator.of(dialogContext).pop(result);
                }
              },
              child: const Text('创建'),
            ),
          ],
        ),
      ),
    );
    name.dispose();
    topic.dispose();
    password.dispose();
    if (created == null || !mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已创建频道：${created.name}')),
    );
  }

  Future<void> _openChannelSettings(Channel channel) async {
    final ChannelSettingsOutcome? outcome =
        await Navigator.of(context).push<ChannelSettingsOutcome>(
      MaterialPageRoute<ChannelSettingsOutcome>(
        builder: (_) => ChannelSettingsPage(
          session: widget.session,
          channel: channel,
        ),
      ),
    );
    if (outcome == null || !mounted) {
      return;
    }
    switch (outcome) {
      case ChannelSettingsSaved(:final Channel channel):
        _controller.replace(channel);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('频道设置已更新：${channel.name}')),
        );
      case ChannelSettingsDeleted(:final String channelId):
        _controller.removeChannel(channelId);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('频道已删除')),
        );
    }
  }

  void _showHostEnrollmentNote() {
    showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('主机注册'),
        content: const Text(
          '主机注册由服主的 Go 主机使用创建服务器时签发的一次性注册令牌完成'
          '（POST /v1/servers/register）。客户端不保存主机令牌，'
          '本界面仅作说明，未提供主机端注册能力。',
        ),
        actions: <Widget>[
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.serverName),
        actions: <Widget>[
          IconButton(
            key: const Key('server-members-button'),
            tooltip: '成员管理',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => ServerMembersPage(
                  session: widget.session,
                  serverId: widget.serverId,
                  serverName: widget.serverName,
                ),
              ),
            ),
            icon: const Icon(Icons.people_outline),
          ),
          IconButton(
            key: const Key('host-enrollment-note'),
            tooltip: '主机注册说明',
            onPressed: _showHostEnrollmentNote,
            icon: const Icon(Icons.info_outline),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: _controller,
        builder: (BuildContext context, _) {
          return Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '频道',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    FilledButton.tonalIcon(
                      key: const Key('create-channel-button'),
                      onPressed: _controller.actionBusy
                          ? null
                          : () => unawaited(_createChannel()),
                      icon: const Icon(Icons.add),
                      label: const Text('创建频道'),
                    ),
                  ],
                ),
              ),
              if (_controller.actionBusy) const LinearProgressIndicator(),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                child: TextField(
                  key: const Key('channels-search'),
                  onChanged: _controller.setQuery,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: '搜索频道名称或主题',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              if (_controller.errorText != null &&
                  _controller.status == ViewStatus.ready)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Text(
                    _controller.errorText!,
                    key: const Key('channels-action-error'),
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              Expanded(
                child: AsyncSection(
                  status: _controller.status,
                  errorText: _controller.errorText,
                  onRetry: () => unawaited(_controller.load(widget.serverId)),
                  emptyText: '该服务器暂无可见频道',
                  child: Builder(
                    builder: (BuildContext context) {
                      final List<Channel> visible = _controller.visibleItems;
                      if (visible.isEmpty) {
                        return ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          children: const <Widget>[
                            Padding(
                              padding: EdgeInsets.symmetric(vertical: 32),
                              child: Center(
                                child: Text(
                                  '没有匹配的频道',
                                  key: Key('channels-no-match'),
                                ),
                              ),
                            ),
                          ],
                        );
                      }
                      return RefreshIndicator(
                        onRefresh: () => _controller.load(widget.serverId),
                        child: ListView.builder(
                          physics: const AlwaysScrollableScrollPhysics(),
                          itemCount: visible.length + 1,
                          itemBuilder: (BuildContext context, int index) {
                            if (index == visible.length) {
                              if (!_controller.hasMore) {
                                return const SizedBox(height: 24);
                              }
                              return Padding(
                                padding: const EdgeInsets.all(16),
                                child: OutlinedButton(
                                  key: const Key('channels-load-more'),
                                  onPressed: _controller.loadingMore
                                      ? null
                                      : () => unawaited(
                                            _controller.loadMore(
                                              widget.serverId,
                                            ),
                                          ),
                                  child: _controller.loadingMore
                                      ? const Text('加载中…')
                                      : const Text('加载更多'),
                                ),
                              );
                            }
                            final Channel channel = visible[index];
                            return ListTile(
                              key: Key('channel-${channel.channelId}'),
                              title: Text(channel.name),
                              subtitle: Text(
                                <String>[
                                  channel.visibility.wireValue,
                                  if (channel.passwordRequired) '需要密码',
                                  if (channel.whitelistEnabled) '白名单',
                                  if (channel.topic != null) channel.topic!,
                                ].join(' · '),
                              ),
                              trailing: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  PopupMenuButton<String>(
                                    key: Key('channel-menu-${channel.channelId}'),
                                    tooltip: '频道设置',
                                    onSelected: (String value) {
                                      if (value == 'settings') {
                                        unawaited(_openChannelSettings(channel));
                                      }
                                    },
                                    itemBuilder: (BuildContext context) =>
                                        const <PopupMenuEntry<String>>[
                                      PopupMenuItem<String>(
                                        value: 'settings',
                                        child: Row(
                                          children: <Widget>[
                                            Icon(Icons.settings_outlined),
                                            SizedBox(width: 10),
                                            Text('频道设置'),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  const Icon(Icons.chevron_right),
                                ],
                              ),
                              onTap: () {
                                Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => ChannelPage(
                                      session: widget.session,
                                      serverId: widget.serverId,
                                      channel: channel,
                                    ),
                                  ),
                                );
                              },
                            );
                          },
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
