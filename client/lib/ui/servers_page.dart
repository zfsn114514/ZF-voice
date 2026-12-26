/// 服务器发现列表与创建服务器。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/servers/recent_servers_store.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/servers_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';
import 'package:zfvoice_client/ui/server_detail_page.dart';
import 'package:zfvoice_client/ui/widgets/async_section.dart';

class ServersPage extends StatelessWidget {
  const ServersPage({
    super.key,
    required this.session,
    required this.controller,
    this.recent,
  });

  final AppSessionController session;
  final ServersController controller;

  /// 最近访问服务器；为 null 时不展示该区域。
  final RecentServersController? recent;

  Future<void> _openServer(
    BuildContext context, {
    required String serverId,
    required String serverName,
    ServerStatus? serverStatus,
  }) async {
    unawaited(
      recent?.record(serverId: serverId, name: serverName) ??
          Future<void>.value(),
    );
    final bool? deleted = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => ServerDetailPage(
          session: session,
          serverId: serverId,
          serverName: serverName,
          serverStatus: serverStatus,
        ),
      ),
    );
    if (!context.mounted) {
      return;
    }
    // 详情页可能修改或删除服务器：返回后刷新列表；仅删除时清理最近访问。
    await controller.load();
    if (deleted == true) {
      await recent?.remove(serverId);
    }
  }

  Future<void> _openServerById(BuildContext context) async {
    final Server? server = await showDialog<Server>(
      context: context,
      builder: (_) => _OpenServerDialog(session: session),
    );
    if (server == null || !context.mounted) {
      return;
    }
    await _openServer(
      context,
      serverId: server.serverId,
      serverName: server.name,
    );
  }

  Future<void> _createServer(BuildContext context) async {
    final TextEditingController name = TextEditingController();
    final TextEditingController description = TextEditingController();
    final TextEditingController region = TextEditingController();
    String? nameError;
    String? formError;
    final ServerEnrollmentResult? enrollment =
        await showDialog<ServerEnrollmentResult>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) => AlertDialog(
          title: const Text('创建服务器'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  key: const Key('server-name'),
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
                  key: const Key('server-description'),
                  controller: description,
                  decoration: const InputDecoration(labelText: '简介（可选，≤500）'),
                ),
                TextField(
                  key: const Key('server-region'),
                  controller: region,
                  decoration: const InputDecoration(labelText: '区域（可选，≤32）'),
                ),
                if (formError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      formError!,
                      key: const Key('server-create-error'),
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
              key: const Key('server-create-confirm'),
              onPressed: () async {
                final String nameText = name.text.trim();
                final String descriptionText = description.text.trim();
                final String regionText = region.text.trim();
                String? localNameError;
                String? localFormError;
                if (nameText.isEmpty || nameText.length > 64) {
                  localNameError = '服务器名称需为 1..64 个字符';
                } else if (descriptionText.length > 500) {
                  localFormError = '简介不能超过 500 个字符';
                } else if (regionText.length > 32) {
                  localFormError = '区域不能超过 32 个字符';
                }
                if (localNameError != null || localFormError != null) {
                  setState(() {
                    nameError = localNameError;
                    formError = localFormError;
                  });
                  return;
                }
                final ServerEnrollmentResult? result = await controller.create(
                  name: nameText,
                  description: descriptionText,
                  region: regionText,
                );
                if (!dialogContext.mounted) {
                  return;
                }
                if (result == null) {
                  setState(
                    () => formError = controller.errorText ?? '创建服务器失败',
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
    description.dispose();
    region.dispose();
    if (enrollment == null || !context.mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('服务器已创建'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text('服务器：${enrollment.server.name}'),
              const SizedBox(height: 8),
              const Text(
                '主机注册令牌仅签发一次，用于在 Go 主机端完成注册；'
                '客户端不保存该令牌，请立即复制到主机端：',
              ),
              const SizedBox(height: 8),
              SelectableText(
                enrollment.enrollmentToken,
                key: const Key('enrollment-token'),
              ),
              const SizedBox(height: 8),
              Text('有效期至：${enrollment.enrollmentExpiresAt.toLocal()}'),
            ],
          ),
        ),
        actions: <Widget>[
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('我已复制'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, _) {
        return Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '我的服务器',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  IconButton(
                    key: const Key('open-server-by-id'),
                    tooltip: '通过 ID 打开',
                    onPressed: controller.actionBusy
                        ? null
                        : () => unawaited(_openServerById(context)),
                    icon: const Icon(Icons.travel_explore),
                  ),
                  const SizedBox(width: 4),
                  FilledButton.tonalIcon(
                    key: const Key('create-server-button'),
                    onPressed: controller.actionBusy
                        ? null
                        : () => unawaited(_createServer(context)),
                    icon: const Icon(Icons.add),
                    label: const Text('创建服务器'),
                  ),
                ],
              ),
            ),
            if (controller.actionBusy) const LinearProgressIndicator(),
            SizedBox(
              height: 132,
              child: _MineSection(
                controller: controller,
                onCreate: () => unawaited(_createServer(context)),
                onOpen: (MyServer entry) => unawaited(
                  _openServer(
                    context,
                    serverId: entry.server.serverId,
                    serverName: entry.server.name,
                    serverStatus: entry.server.status,
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '公开服务器（在线）',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                ],
              ),
            ),
            if (recent != null)
              ListenableBuilder(
                listenable: recent!,
                builder: (BuildContext context, _) {
                  final List<RecentServer> items = recent!.items;
                  if (items.isEmpty) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Text(
                              '最近访问',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                            const Spacer(),
                            TextButton(
                              key: const Key('recent-servers-clear'),
                              onPressed: () => unawaited(recent!.clear()),
                              child: const Text('清空'),
                            ),
                          ],
                        ),
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          children: <Widget>[
                            for (final RecentServer server in items)
                              InputChip(
                                key: Key('recent-server-${server.serverId}'),
                                avatar: const Icon(Icons.history, size: 16),
                                label: Text(server.name),
                                onPressed: () => unawaited(
                                  _openServer(
                                    context,
                                    serverId: server.serverId,
                                    serverName: server.name,
                                  ),
                                ),
                                onDeleted: () => unawaited(
                                  recent!.remove(server.serverId),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: TextField(
                key: const Key('servers-search'),
                onChanged: controller.setQuery,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  hintText: '搜索服务器名称或区域',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            if (controller.errorText != null &&
                controller.status == ViewStatus.ready)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  controller.errorText!,
                  key: const Key('servers-action-error'),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            Expanded(
              child: AsyncSection(
                status: controller.status,
                errorText: controller.errorText,
                onRetry: () => unawaited(controller.load()),
                emptyText: '暂无公开服务器',
                child: Builder(
                  builder: (BuildContext context) {
                    final List<ServerSummary> visible = controller.visibleItems;
                    if (visible.isEmpty) {
                      return ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        children: const <Widget>[
                          Padding(
                            padding: EdgeInsets.symmetric(vertical: 32),
                            child: Center(
                              child: Text(
                                '没有匹配的服务器',
                                key: Key('servers-no-match'),
                              ),
                            ),
                          ),
                        ],
                      );
                    }
                    return RefreshIndicator(
                      onRefresh: () => controller.load(),
                      child: ListView.builder(
                        physics: const AlwaysScrollableScrollPhysics(),
                        itemCount: visible.length + 1,
                        itemBuilder: (BuildContext context, int index) {
                          if (index == visible.length) {
                            if (!controller.hasMore) {
                              return const SizedBox(height: 24);
                            }
                            return Padding(
                              padding: const EdgeInsets.all(16),
                              child: OutlinedButton(
                                key: const Key('servers-load-more'),
                                onPressed: controller.loadingMore
                                    ? null
                                    : () => unawaited(controller.loadMore()),
                                child: controller.loadingMore
                                    ? const Text('加载中…')
                                    : const Text('加载更多'),
                              ),
                            );
                          }
                          final ServerSummary server = visible[index];
                          return ListTile(
                            key: Key('server-${server.serverId}'),
                            title: Text(server.name),
                            subtitle: Text(
                              <String>[
                                if (server.region != null) server.region!,
                                '在线 ${server.onlineUserCount}',
                                server.status.wireValue,
                              ].join(' · '),
                            ),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () {
                              unawaited(
                                _openServer(
                                  context,
                                  serverId: server.serverId,
                                  serverName: server.name,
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
    );
  }
}

/// 输入服务器 UUIDv7 后读取公开元数据并打开详情。
class _OpenServerDialog extends StatefulWidget {
  const _OpenServerDialog({required this.session});

  final AppSessionController session;

  @override
  State<_OpenServerDialog> createState() => _OpenServerDialogState();
}

class _OpenServerDialogState extends State<_OpenServerDialog> {
  String _value = '';
  String? _error;
  bool _busy = false;

  Future<void> _submit() async {
    if (_busy) {
      return;
    }
    final String id = _value.trim();
    if (!isUuidV7(id)) {
      setState(() => _error = '请输入有效的服务器 UUIDv7');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final Result<Server> result = await widget.session.client.servers.get(id);
    if (!mounted) {
      return;
    }
    result.when(
      success: (Server server) => Navigator.of(context).pop(server),
      failure: (AppError error) => setState(() {
        _busy = false;
        _error = error.message;
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('通过服务器 ID 打开'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text('非公开服务器不会出现在发现列表，可通过服务器 UUIDv7 直接打开。'),
          const SizedBox(height: 12),
          TextField(
            key: const Key('open-server-id-input'),
            autofocus: true,
            enabled: !_busy,
            textInputAction: TextInputAction.done,
            onChanged: (String value) => setState(() => _value = value),
            onSubmitted: (_) => unawaited(_submit()),
            decoration: const InputDecoration(
              labelText: '服务器 ID',
              hintText: '019a0000-0000-7000-8000-000000000003',
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _error!,
                key: const Key('open-server-id-error'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          if (_busy) const LinearProgressIndicator(),
        ],
      ),
      actions: <Widget>[
        TextButton(
          key: const Key('open-server-id-cancel'),
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('open-server-id-confirm'),
          onPressed: _busy ? null : () => unawaited(_submit()),
          child: const Text('打开'),
        ),
      ],
    );
  }
}
/// 「我的服务器」分区：紧凑展示，独立于公开发现列表的加载/错误状态。
class _MineSection extends StatelessWidget {
  const _MineSection({
    required this.controller,
    required this.onCreate,
    required this.onOpen,
  });

  final ServersController controller;
  final VoidCallback onCreate;
  final void Function(MyServer entry) onOpen;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    switch (controller.mineStatus) {
      case ViewStatus.loading:
        return const Center(
          child: SizedBox(
            height: 20,
            width: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        );
      case ViewStatus.error:
      case ViewStatus.rateLimited:
      case ViewStatus.unauthorized:
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: <Widget>[
              Icon(Icons.error_outline, color: theme.colorScheme.error, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  controller.mineStatus == ViewStatus.unauthorized
                      ? '登录已失效，请重新登录'
                      : (controller.mineErrorText ?? '我的服务器加载失败'),
                  key: const Key('mine-servers-error'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall,
                ),
              ),
              TextButton(
                key: const Key('mine-servers-retry'),
                onPressed: controller.loadMine,
                child: const Text('重试'),
              ),
            ],
          ),
        );
      case ViewStatus.empty:
      case ViewStatus.idle:
        return _MineEmpty(onCreate: onCreate);
      case ViewStatus.ready:
        return ListView.builder(
          key: const Key('mine-servers-list'),
          itemCount: controller.mineItems.length,
          itemBuilder: (BuildContext context, int index) {
            final MyServer entry = controller.mineItems[index];
            return ListTile(
              key: Key('mine-server-${entry.server.serverId}'),
              dense: true,
              title: Text(entry.server.name),
              subtitle: Text(
                <String>[
                  if (entry.server.region != null) entry.server.region!,
                  '在线 ${entry.server.onlineUserCount}',
                  _roleLabel(entry.role),
                ].join(' · '),
              ),
              trailing: _MineTrailing(
                role: entry.role,
                status: entry.server.status,
              ),
              onTap: () => onOpen(entry),
            );
          },
        );
    }
  }
}

/// 「我的服务器」空态：文案 + 复用现有创建流程的按钮。
class _MineEmpty extends StatelessWidget {
  const _MineEmpty({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: <Widget>[
          const Expanded(
            child: Text(
              '暂无自己拥有或加入的服务器',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 12),
          FilledButton.tonalIcon(
            key: const Key('create-server-empty'),
            onPressed: onCreate,
            icon: const Icon(Icons.add),
            label: const Text('创建服务器'),
          ),
        ],
      ),
    );
  }
}

class _MineTrailing extends StatelessWidget {
  const _MineTrailing({required this.role, required this.status});

  final ServerRole role;
  final ServerStatus status;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        _RoleChip(role: role),
        _StatusBadge(status: status),
        Icon(Icons.chevron_right, color: theme.colorScheme.onSurfaceVariant),
      ],
    );
  }
}

class _RoleChip extends StatelessWidget {
  const _RoleChip({required this.role});

  final ServerRole role;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final (String text, Color background, Color foreground) = switch (role) {
      ServerRole.owner => (
          '服主',
          theme.colorScheme.primaryContainer,
          theme.colorScheme.onPrimaryContainer,
        ),
      ServerRole.admin => (
          '管理员',
          theme.colorScheme.tertiaryContainer,
          theme.colorScheme.onTertiaryContainer,
        ),
      ServerRole.member => (
          '成员',
          theme.colorScheme.surfaceContainerHighest,
          theme.colorScheme.onSurfaceVariant,
        ),
      ServerRole.guest => (
          '访客',
          theme.colorScheme.surfaceContainerHighest,
          theme.colorScheme.onSurfaceVariant,
        ),
      ServerRole.unknown => (
          '未知',
          theme.colorScheme.surfaceContainerHighest,
          theme.colorScheme.onSurfaceVariant,
        ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: theme.textTheme.labelSmall?.copyWith(color: foreground),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.status});

  final ServerStatus status;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final (String text, Color background, Color foreground) = switch (status) {
      ServerStatus.online => (
          '在线',
          theme.colorScheme.primaryContainer,
          theme.colorScheme.onPrimaryContainer,
        ),
      ServerStatus.offline => (
          '主机离线',
          theme.colorScheme.errorContainer,
          theme.colorScheme.onErrorContainer,
        ),
      ServerStatus.unknown => (
          '状态未知',
          theme.colorScheme.surfaceContainerHighest,
          theme.colorScheme.onSurfaceVariant,
        ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: theme.textTheme.labelSmall?.copyWith(color: foreground),
      ),
    );
  }
}

String _roleLabel(ServerRole role) => switch (role) {
      ServerRole.owner => '服主',
      ServerRole.admin => '管理员',
      ServerRole.member => '成员',
      ServerRole.guest => '访客',
      ServerRole.unknown => '未知',
    };
