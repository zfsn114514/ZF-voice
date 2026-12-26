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
                      '公开服务器',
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
