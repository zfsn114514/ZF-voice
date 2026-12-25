/// 直播广场：公开直播目录、详情与开播申请。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/livestreams_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';
import 'package:zfvoice_client/ui/widgets/async_section.dart';

class LivestreamsPage extends StatelessWidget {
  const LivestreamsPage({
    super.key,
    required this.session,
    required this.controller,
  });

  final AppSessionController session;
  final LivestreamsController controller;

  Future<void> _showDetail(BuildContext context, String livestreamId) async {
    final Livestream? detail = await controller.loadDetail(livestreamId);
    if (!context.mounted) {
      return;
    }
    if (detail == null) {
      return;
    }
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
              Text('开播时间：${detail.startedAt!.toLocal()}'),
            const SizedBox(height: 8),
            const Text('音视频播放尚未接入（无 LiveKit 媒体实现）。'),
          ],
        ),
        actions: <Widget>[
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _requestLivestream(BuildContext context) async {
    final TextEditingController serverId = TextEditingController();
    final TextEditingController channelId = TextEditingController();
    final TextEditingController title = TextEditingController();
    final LivestreamRequest? created = await showDialog<LivestreamRequest>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('申请开播'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                key: const Key('livestream-server-id'),
                controller: serverId,
                decoration: const InputDecoration(labelText: '服务器 ID（UUIDv7）'),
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
              final LivestreamRequest? result = await controller.request(
                serverId: serverId.text.trim(),
                channelId: channelId.text.trim(),
                title: title.text.trim(),
              );
              if (dialogContext.mounted) {
                Navigator.of(dialogContext).pop(result);
              }
            },
            child: const Text('提交申请'),
          ),
        ],
      ),
    );
    serverId.dispose();
    channelId.dispose();
    title.dispose();
    if (created == null || !context.mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('申请已提交：${created.requestId}（${created.status.wireValue}）')),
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
                child: ListView.builder(
                  itemCount: controller.items.length + 1,
                  itemBuilder: (BuildContext context, int index) {
                    if (index == controller.items.length) {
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
                          child: const Text('加载更多'),
                        ),
                      );
                    }
                    final Livestream livestream = controller.items[index];
                    return ListTile(
                      key: Key('livestream-${livestream.livestreamId}'),
                      title: Text(livestream.title),
                      subtitle: Text(
                        '${livestream.serverName} · ${livestream.state.wireValue}'
                        ' · 观看 ${livestream.viewerCount}',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () =>
                          unawaited(_showDetail(context, livestream.livestreamId)),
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
