/// 服务器详情：频道列表、创建频道与主机注册说明。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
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
    this.serverStatus,
  });

  final AppSessionController session;
  final String serverId;
  final String serverName;

  /// 服务器在线状态；离线时展示提示条，但不把整页判为错误。
  final ServerStatus? serverStatus;

  @override
  State<ServerDetailPage> createState() => _ServerDetailPageState();
}

class _ServerDetailPageState extends State<ServerDetailPage> {
  late final ChannelsController _controller =
      ChannelsController(widget.session);

  Server? _server;
  String? _serverError;
  bool _serverBusy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_controller.load(widget.serverId));
    unawaited(_loadServer());
  }

  Future<void> _loadServer() async {
    final Result<Server> result =
        await widget.session.client.servers.get(widget.serverId);
    if (!mounted) {
      return;
    }
    result.when(
      success: (Server server) => setState(() {
        _server = server;
        _serverError = null;
      }),
      failure: (AppError error) => setState(() {
        _serverError = describeError(error);
      }),
    );
  }

  Future<void> _editServer() async {
    final Server? server = _server;
    if (server == null) {
      return;
    }
    final TextEditingController name = TextEditingController(text: server.name);
    final TextEditingController description =
        TextEditingController(text: server.description ?? '');
    final TextEditingController region =
        TextEditingController(text: server.region ?? '');
    bool discoveryVisible = server.discoveryVisible;
    String? nameError;
    String? formError;
    final bool? save = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) => AlertDialog(
          title: const Text('编辑服务器'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  key: const Key('server-edit-name'),
                  controller: name,
                  onChanged: (_) {
                    if (nameError != null) {
                      setState(() => nameError = null);
                    }
                  },
                  decoration: InputDecoration(
                    labelText: '名称（1..64）',
                    errorText: nameError,
                  ),
                ),
                TextField(
                  key: const Key('server-edit-description'),
                  controller: description,
                  decoration: const InputDecoration(labelText: '简介（≤500）'),
                ),
                TextField(
                  key: const Key('server-edit-region'),
                  controller: region,
                  decoration: const InputDecoration(labelText: '区域（≤32）'),
                ),
                SwitchListTile(
                  key: const Key('server-edit-discovery'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('在发现列表展示'),
                  value: discoveryVisible,
                  onChanged: (bool value) =>
                      setState(() => discoveryVisible = value),
                ),
                if (formError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      formError!,
                      key: const Key('server-edit-error'),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('server-edit-save'),
              onPressed: () {
                final String nextName = name.text.trim();
                final String nextDescription = description.text.trim();
                final String nextRegion = region.text.trim();
                String? localNameError;
                String? localFormError;
                if (nextName.isEmpty || nextName.length > 64) {
                  localNameError = '服务器名称需为 1..64 个字符';
                } else if (nextDescription.length > 500) {
                  localFormError = '简介不能超过 500 个字符';
                } else if (nextRegion.length > 32) {
                  localFormError = '区域不能超过 32 个字符';
                }
                if (localNameError != null || localFormError != null) {
                  setState(() {
                    nameError = localNameError;
                    formError = localFormError;
                  });
                  return;
                }
                Navigator.of(dialogContext).pop(true);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    final String nextName = name.text.trim();
    final String nextDescription = description.text.trim();
    final String nextRegion = region.text.trim();
    // 对话框退场动画期间仍可能重建 TextField，故这里不立即 dispose 控制器；
    // 它们随本次调用结束被 GC 回收（与创建服务器对话框的处理一致）。
    if (save != true || !mounted) {
      return;
    }
    setState(() => _serverBusy = true);
    final Result<Server> result = await widget.session.client.servers.update(
      widget.serverId,
      UpdateServerRequest(
        name: nextName,
        description: nextDescription,
        region: Present<String?>(nextRegion.isEmpty ? null : nextRegion),
        discoveryVisible: discoveryVisible,
      ),
    );
    if (!mounted) {
      return;
    }
    setState(() => _serverBusy = false);
    result.when(
      success: (Server updated) {
        setState(() {
          _server = updated;
          _serverError = null;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('服务器信息已更新')),
        );
      },
      failure: (AppError error) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(describeError(error))),
        );
      },
    );
  }

  Future<void> _deleteServer() async {
    final Server? server = _server;
    if (server == null) {
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('删除服务器'),
        content: Text(
          '将删除「${server.name}」及其频道、消息与成员关系，操作不可撤销。'
          '请输入服务器名称确认：',
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('server-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('server-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() => _serverBusy = true);
    final Result<void> result =
        await widget.session.client.servers.delete(widget.serverId);
    if (!mounted) {
      return;
    }
    setState(() => _serverBusy = false);
    result.when(
      success: (void _) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('服务器已删除')),
        );
        Navigator.of(context).pop(true);
      },
      failure: (AppError error) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(describeError(error))),
        );
      },
    );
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
    final TextEditingController maxMembers = TextEditingController();
    String? nameError;
    String? passwordError;
    String? maxMembersError;
    String? formError;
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
                  onChanged: (_) {
                    if (nameError != null) {
                      setState(() => nameError = null);
                    }
                  },
                  decoration: InputDecoration(
                    labelText: '名称（1..64）',
                    errorText: nameError,
                  ),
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
                  onChanged: (_) {
                    if (passwordError != null) {
                      setState(() => passwordError = null);
                    }
                  },
                  decoration: InputDecoration(
                    labelText: '频道密码（可选，8..128）',
                    errorText: passwordError,
                  ),
                ),
                TextField(
                  key: const Key('channel-max-members'),
                  controller: maxMembers,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: '人数上限（可选，正整数）',
                    errorText: maxMembersError,
                  ),
                ),
                if (formError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      formError!,
                      key: const Key('channel-create-error'),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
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
                final String nameText = name.text.trim();
                final String topicText = topic.text.trim();
                final String passwordText = password.text;
                final String maxText = maxMembers.text.trim();
                final int? limit =
                    maxText.isEmpty ? null : int.tryParse(maxText);
                String? localNameError;
                String? localPasswordError;
                String? localMaxError;
                String? localFormError;
                if (nameText.isEmpty || nameText.length > 64) {
                  localNameError = '频道名称需为 1..64 个字符';
                } else if (topicText.length > 280) {
                  localFormError = '频道主题不能超过 280 个字符';
                } else if (passwordText.isNotEmpty &&
                    (passwordText.length < 8 || passwordText.length > 128)) {
                  localPasswordError = '频道密码需为 8..128 个字符';
                } else if (maxText.isNotEmpty && (limit == null || limit < 1)) {
                  localMaxError = '人数上限需为正整数';
                }
                if (localNameError != null ||
                    localPasswordError != null ||
                    localMaxError != null ||
                    localFormError != null) {
                  setState(() {
                    nameError = localNameError;
                    passwordError = localPasswordError;
                    maxMembersError = localMaxError;
                    formError = localFormError;
                  });
                  return;
                }
                setState(() {
                  nameError = null;
                  passwordError = null;
                  maxMembersError = null;
                  formError = null;
                });
                final Channel? result = await _controller.create(
                  serverId: widget.serverId,
                  name: nameText,
                  topic: topicText,
                  visibility: visibility,
                  password: passwordText,
                  whitelistEnabled: visibility == ChannelVisibility.private,
                  maxMembers: limit,
                );
                if (!dialogContext.mounted) {
                  return;
                }
                if (result == null) {
                  setState(
                    () => formError = _controller.errorText ?? '创建频道失败',
                  );
                  return;
                }
                Navigator.of(dialogContext).pop(result);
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

  Future<void> _rotateHostToken() async {
    if (_serverBusy) {
      return;
    }
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('轮换主机令牌'),
        content: const Text(
          '旧主机令牌会立即失效，Go 主机需要更新为新令牌才能继续上报心跳。'
          '新令牌只显示一次，请立即复制并妥善保存。',
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('rotate-host-token-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('rotate-host-token-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('轮换'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() => _serverBusy = true);
    final Result<HostTokenRotationResult> result =
        await widget.session.client.servers.rotateHostToken(widget.serverId);
    if (!mounted) {
      return;
    }
    setState(() => _serverBusy = false);
    result.when(
      success: (HostTokenRotationResult value) {
        unawaited(_showRotatedToken(value));
      },
      failure: (AppError error) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('轮换失败：${error.safeMessage}')),
        );
      },
    );
  }

  Future<void> _showRotatedToken(HostTokenRotationResult value) async {
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: const Key('rotated-host-token-dialog'),
        title: const Text('新的主机令牌'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text('此令牌只显示一次，请立即复制并更新 Go 主机配置。'),
            const SizedBox(height: 12),
            SelectableText(
              value.hostToken,
              key: const Key('rotated-host-token'),
            ),
            const SizedBox(height: 8),
            Text('到期：${value.hostTokenExpiresAt.toLocal()}'),
          ],
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('copy-rotated-host-token'),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: value.hostToken));
              messenger.showSnackBar(
                const SnackBar(content: Text('主机令牌已复制')),
              );
            },
            child: const Text('复制'),
          ),
          FilledButton(
            key: const Key('rotate-host-token-close'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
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
          if (_server?.ownerId == widget.session.session?.user.userId)
            IconButton(
              key: const Key('rotate-host-token-button'),
              tooltip: '轮换主机令牌',
              onPressed:
                  _serverBusy ? null : () => unawaited(_rotateHostToken()),
              icon: const Icon(Icons.vpn_key_outlined),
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
          final ColorScheme colors = Theme.of(context).colorScheme;
          return Column(
            children: <Widget>[
if (_server != null || _serverError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Card(
                    margin: EdgeInsets.zero,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                      child: _server == null
                          ? Row(
                              children: <Widget>[
                                Expanded(
                                  child: Text(
                                    _serverError ?? '无法加载服务器信息',
                                    key: const Key('server-info-error'),
                                    style: TextStyle(
                                      color:
                                          Theme.of(context).colorScheme.error,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  key: const Key('server-info-retry'),
                                  tooltip: '重试',
                                  onPressed: () => unawaited(_loadServer()),
                                  icon: const Icon(Icons.refresh),
                                ),
                              ],
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  _server!.name,
                                  key: const Key('server-info-name'),
                                  style:
                                      Theme.of(context).textTheme.titleMedium,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  _server!.description?.isNotEmpty == true
                                      ? _server!.description!
                                      : '暂无简介',
                                  key: const Key('server-info-description'),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  <String>[
                                    if (_server!.region != null)
                                      _server!.region!,
                                    _server!.status.wireValue,
                                    '在线 ${_server!.onlineUserCount}',
                                    if (!_server!.discoveryVisible) '未公开',
                                  ].join(' · '),
                                  key: const Key('server-info-meta'),
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                                Row(
                                  children: <Widget>[
                                    Text(
                                      '服务器 ID',
                                      style:
                                          Theme.of(context).textTheme.bodySmall,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: SelectableText(
                                        widget.serverId,
                                        key: const Key('server-id'),
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall
                                            ?.copyWith(
                                              fontFamily: 'monospace',
                                            ),
                                      ),
                                    ),
                                    IconButton(
                                      key: const Key('copy-server-id'),
                                      tooltip: '复制服务器 ID',
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () {
                                        Clipboard.setData(
                                          ClipboardData(text: widget.serverId),
                                        );
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          const SnackBar(
                                            content: Text('服务器 ID 已复制'),
                                          ),
                                        );
                                      },
                                      icon: const Icon(Icons.copy, size: 18),
                                    ),
                                  ],
                                ),
                                Row(
                                  children: <Widget>[
                                    TextButton.icon(
                                      key: const Key('server-edit'),
                                      onPressed: _serverBusy
                                          ? null
                                          : () => unawaited(_editServer()),
                                      icon: const Icon(Icons.edit_outlined),
                                      label: const Text('编辑'),
                                    ),
                                    TextButton.icon(
                                      key: const Key('server-delete'),
                                      onPressed: _serverBusy
                                          ? null
                                          : () => unawaited(_deleteServer()),
                                      icon: const Icon(
                                        Icons.delete_outline,
                                        color: Colors.redAccent,
                                      ),
                                      label: const Text(
                                        '删除',
                                        style:
                                            TextStyle(color: Colors.redAccent),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                    ),
                  ),
                ),
              if (_serverBusy) const LinearProgressIndicator(),
              if (widget.serverStatus == ServerStatus.offline)
                Container(
                  key: const Key('server-offline-banner'),
                  margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colors.errorContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.cloud_off, color: colors.onErrorContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '主机离线，频道与语音可能不可用',
                          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                color: colors.onErrorContainer,
                              ),
                        ),
                      ),
                    ],
                  ),
                ),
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
                                    key: Key(
                                        'channel-menu-${channel.channelId}'),
                                    tooltip: '频道设置',
                                    onSelected: (String value) {
                                      if (value == 'settings') {
                                        unawaited(
                                            _openChannelSettings(channel));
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
