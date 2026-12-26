/// 直播广场：公开直播目录、详情与开播申请。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/core/time_format.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/livestreams_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';
import 'package:zfvoice_client/ui/livestream_requests_page.dart';
import 'package:zfvoice_client/ui/livestream_watch_page.dart';
import 'package:zfvoice_client/ui/widgets/async_section.dart';

class LivestreamsPage extends StatelessWidget {
  const LivestreamsPage({
    super.key,
    required this.session,
    required this.controller,
    this.voiceGateway,
    this.voiceSettingsStore,
    this.watchHeartbeatEnabled = true,
  });

  final AppSessionController session;
  final LivestreamsController controller;

  /// 观看页使用的语音网关工厂（测试注入内存替身）。
  final VoiceRoomGateway Function()? voiceGateway;

  /// 观看页使用的播放设置存储。
  final VoiceSettingsStore? voiceSettingsStore;

  /// 观看页是否上报心跳（测试关闭）。
  final bool watchHeartbeatEnabled;

  static final RegExp _uuidV7 = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  Future<void> _showDetail(BuildContext context, String livestreamId) async {
    final Livestream? detail = await controller.loadDetail(livestreamId);
    if (!context.mounted) {
      return;
    }
    if (detail == null) {
      return;
    }
    final bool canWatch = detail.state == LivestreamState.live ||
        detail.state == LivestreamState.approved;
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(detail.title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('服务器：${detail.serverName}'),
            Text('状态：${detail.state.wireValue}'),
            Text('观看人数：${detail.viewerCount}'),
            if (detail.startedAt != null)
              Text('开播时间：${formatDateTime(detail.startedAt!)}'),
            const SizedBox(height: 8),
            Text(
              canWatch ? '可以以观众身份进入，仅接收画面与声音，不会发布麦克风。' : '当前状态不可观看，直播开播后可进入。',
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('livestream-review-server'),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              unawaited(
                Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => LivestreamRequestsPage(
                      session: session,
                      initialServerId: detail.serverId,
                    ),
                  ),
                ),
              );
            },
            child: const Text('审批此服务器'),
          ),
          if (canWatch)
            TextButton(
              key: const Key('livestream-end'),
              onPressed: () => unawaited(
                _endLivestream(context, dialogContext, detail),
              ),
              child: const Text('结束直播'),
            ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
          if (canWatch)
            FilledButton.icon(
              key: const Key('livestream-open-watch'),
              onPressed: () {
                Navigator.of(dialogContext).pop();
                unawaited(_openWatch(context, detail));
              },
              icon: const Icon(Icons.play_arrow),
              label: const Text('观看直播'),
            ),
        ],
      ),
    );
  }

  /// 结束直播：二次确认后调用接口，关闭详情并刷新广场。
  Future<void> _endLivestream(
    BuildContext context,
    BuildContext dialogContext,
    Livestream detail,
  ) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext confirmContext) => AlertDialog(
        title: const Text('结束直播'),
        content: Text('确定结束「${detail.title}」吗？观众将立即断开观看。'),
        actions: <Widget>[
          TextButton(
            key: const Key('livestream-end-cancel'),
            onPressed: () => Navigator.of(confirmContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('livestream-end-confirm'),
            onPressed: () => Navigator.of(confirmContext).pop(true),
            child: const Text('结束直播'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) {
      return;
    }
    final bool ok = await controller.endLivestream(detail.livestreamId);
    if (!context.mounted) {
      return;
    }
    if (dialogContext.mounted) {
      Navigator.of(dialogContext).pop();
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? '直播已结束' : (controller.errorText ?? '结束直播失败')),
      ),
    );
    if (ok) {
      unawaited(controller.load());
    }
  }

  Future<void> _openWatch(BuildContext context, Livestream detail) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LivestreamWatchPage(
          session: session,
          livestream: detail,
          voiceGateway: voiceGateway,
          voiceSettingsStore: voiceSettingsStore,
          heartbeatEnabled: watchHeartbeatEnabled,
        ),
      ),
    );
    if (context.mounted) {
      unawaited(controller.load());
    }
  }

  Future<void> _requestLivestream(BuildContext context) async {
    final TextEditingController serverId = TextEditingController();
    final TextEditingController channelId = TextEditingController();
    final TextEditingController title = TextEditingController();
    String? formError;
    final LivestreamRequest? created = await showDialog<LivestreamRequest>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) => AlertDialog(
          title: const Text('申请开播'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  key: const Key('livestream-server-id'),
                  controller: serverId,
                  decoration:
                      const InputDecoration(labelText: '服务器 ID（UUIDv7）'),
                ),
                TextField(
                  key: const Key('livestream-channel-id'),
                  controller: channelId,
                  decoration: const InputDecoration(labelText: '频道 ID（UUIDv7）'),
                ),
                TextField(
                  key: const Key('livestream-title'),
                  controller: title,
                  decoration: const InputDecoration(labelText: '直播标题（1..120）'),
                ),
                if (formError != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      formError!,
                      key: const Key('livestream-request-error'),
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
              key: const Key('livestream-request-confirm'),
              onPressed: () async {
                final String serverIdText = serverId.text.trim();
                final String channelIdText = channelId.text.trim();
                final String titleText = title.text.trim();
                String? localError;
                if (!_uuidV7.hasMatch(serverIdText)) {
                  localError = '请输入合法的 UUIDv7 服务器 ID';
                } else if (!_uuidV7.hasMatch(channelIdText)) {
                  localError = '请输入合法的 UUIDv7 频道 ID';
                } else if (titleText.isEmpty || titleText.length > 120) {
                  localError = '直播标题需为 1..120 个字符';
                }
                if (localError != null) {
                  setState(() => formError = localError);
                  return;
                }
                final LivestreamRequest? result = await controller.request(
                  serverId: serverIdText,
                  channelId: channelIdText,
                  title: titleText,
                );
                if (!dialogContext.mounted) {
                  return;
                }
                if (result == null) {
                  setState(
                    () => formError = controller.errorText ?? '提交申请失败',
                  );
                  return;
                }
                Navigator.of(dialogContext).pop(result);
              },
              child: const Text('提交申请'),
            ),
          ],
        ),
      ),
    );
    serverId.dispose();
    channelId.dispose();
    title.dispose();
    if (created == null || !context.mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
          content:
              Text('申请已提交：${created.requestId}（${created.status.wireValue}）')),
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
                      '直播广场',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  OutlinedButton.icon(
                    key: const Key('livestream-requests-entry'),
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            LivestreamRequestsPage(session: session),
                      ),
                    ),
                    icon: const Icon(Icons.fact_check_outlined),
                    label: const Text('审批'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    key: const Key('request-livestream-button'),
                    onPressed: controller.actionBusy
                        ? null
                        : () => unawaited(_requestLivestream(context)),
                    icon: const Icon(Icons.videocam_outlined),
                    label: const Text('申请开播'),
                  ),
                ],
              ),
            ),
            if (controller.actionBusy) const LinearProgressIndicator(),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: TextField(
                key: const Key('livestreams-search'),
                onChanged: controller.setQuery,
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  hintText: '搜索直播标题或服务器',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: <Widget>[
                  for (final (LivestreamScope scope, String label)
                      in <(LivestreamScope, String)>[
                    (LivestreamScope.all, '全部'),
                    (LivestreamScope.live, '直播中'),
                    (LivestreamScope.upcoming, '待开播'),
                    (LivestreamScope.ended, '已结束'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        key: Key('livestream-scope-${scope.name}'),
                        label: Text(label),
                        selected: controller.scope == scope,
                        onSelected: (_) => controller.setScope(scope),
                      ),
                    ),
                ],
              ),
            ),
            if (controller.errorText != null &&
                controller.status == ViewStatus.ready)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  controller.errorText!,
                  key: const Key('livestreams-action-error'),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            Expanded(
              child: AsyncSection(
                status: controller.status,
                errorText: controller.errorText,
                onRetry: () => unawaited(controller.load()),
                emptyText: '暂无直播',
                child: Builder(
                  builder: (BuildContext context) {
                    final List<Livestream> visible = controller.visibleItems;
                    if (visible.isEmpty) {
                      return ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        children: const <Widget>[
                          Padding(
                            padding: EdgeInsets.symmetric(vertical: 32),
                            child: Center(
                              child: Text(
                                '没有匹配的直播',
                                key: Key('livestreams-no-match'),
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
                                key: const Key('livestreams-load-more'),
                                onPressed: controller.loadingMore
                                    ? null
                                    : () => unawaited(controller.loadMore()),
                                child: controller.loadingMore
                                    ? const Text('加载中…')
                                    : const Text('加载更多'),
                              ),
                            );
                          }
                          final Livestream livestream = visible[index];
                          return ListTile(
                            key: Key('livestream-${livestream.livestreamId}'),
                            title: Text(livestream.title),
                            subtitle: Text(
                              '${livestream.serverName} · '
                              '${livestream.state.wireValue}'
                              ' · 观看 ${livestream.viewerCount}',
                            ),
                            trailing: const Icon(Icons.chevron_right),
                            onTap: () => unawaited(
                              _showDetail(context, livestream.livestreamId),
                            ),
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
