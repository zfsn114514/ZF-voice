/// 开播申请审批：按服务器加载申请，批准或拒绝（可填理由）。
library;

import 'dart:async';

import 'package:flutter/material.dart' hide Page;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/core/time_format.dart';
import 'package:zfvoice_client/features/control_plane/enums.dart'
    show LivestreamRequestStatus;
import 'package:zfvoice_client/features/control_plane/models.dart'
    show LivestreamDecisionResult, LivestreamRequest, Page;
import 'package:zfvoice_client/features/control_plane/requests.dart'
    show LivestreamDecisionRequest, Present;
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

class LivestreamRequestsPage extends StatefulWidget {
  const LivestreamRequestsPage({
    super.key,
    required this.session,
    this.initialServerId,
  });

  final AppSessionController session;

  /// 从服务器详情进入时预填的服务器 ID。
  final String? initialServerId;

  @override
  State<LivestreamRequestsPage> createState() => _LivestreamRequestsPageState();
}

class _LivestreamRequestsPageState extends State<LivestreamRequestsPage> {
  late final TextEditingController _serverId =
      TextEditingController(text: widget.initialServerId ?? '');

  final List<LivestreamRequest> _items = <LivestreamRequest>[];
  String? _cursor;
  bool _hasMore = false;
  bool _loading = false;
  bool _loadingMore = false;
  bool _busy = false;
  bool _loaded = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if ((widget.initialServerId ?? '').isNotEmpty) {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _serverId.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final String serverId = _serverId.text.trim();
    if (serverId.isEmpty) {
      setState(() => _error = '请输入服务器 ID');
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    final Result<Page<LivestreamRequest>> result =
        await widget.session.client.livestreams.listRequests(serverId);
    if (!mounted) {
      return;
    }
    result.when(
      success: (Page<LivestreamRequest> page) {
        setState(() {
          _items
            ..clear()
            ..addAll(page.items);
          _cursor = page.nextCursor;
          _hasMore = page.hasMore;
          _loaded = true;
          _loading = false;
        });
      },
      failure: (AppError error) {
        setState(() {
          _loading = false;
          _error = describeError(error);
        });
      },
    );
  }

  Future<void> _loadMore() async {
    final String? cursor = _cursor;
    if (cursor == null || _loadingMore || _loading) {
      return;
    }
    setState(() => _loadingMore = true);
    final Result<Page<LivestreamRequest>> result =
        await widget.session.client.livestreams.listRequests(
      _serverId.text.trim(),
      cursor: cursor,
    );
    if (!mounted) {
      return;
    }
    setState(() => _loadingMore = false);
    result.when(
      success: (Page<LivestreamRequest> page) {
        setState(() {
          _items.addAll(page.items);
          _cursor = page.nextCursor;
          _hasMore = page.hasMore;
        });
      },
      failure: (AppError error) => setState(() => _error = describeError(error)),
    );
  }

  Future<void> _decide(
    LivestreamRequest request, {
    required bool approved,
    String? reason,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final Result<LivestreamDecisionResult> result =
        await widget.session.client.livestreams.decide(
      request.serverId,
      request.requestId,
      LivestreamDecisionRequest(
        approved: approved,
        reason: reason == null ? null : Present<String?>(reason),
      ),
    );
    if (!mounted) {
      return;
    }
    setState(() => _busy = false);
    result.when(
      success: (LivestreamDecisionResult decision) {
        final int index =
            _items.indexWhere((LivestreamRequest r) => r.requestId == request.requestId);
        setState(() {
          if (index >= 0) {
            _items[index] = decision.request;
          }
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(approved ? '已批准开播申请' : '已拒绝开播申请')),
        );
      },
      failure: (AppError error) => setState(() => _error = describeError(error)),
    );
  }

  Future<void> _reject(LivestreamRequest request) async {
    final TextEditingController reason = TextEditingController();
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('拒绝申请'),
        content: TextField(
          key: const Key('livestream-request-reject-reason'),
          controller: reason,
          maxLength: 500,
          decoration: const InputDecoration(labelText: '理由（可选，≤500）'),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('livestream-request-reject-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('拒绝'),
          ),
        ],
      ),
    );
    final String text = reason.text.trim();
    if (confirmed != true || !mounted) {
      return;
    }
    await _decide(request, approved: false, reason: text.isEmpty ? null : text);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: const Key('livestream-requests-page'),
      appBar: AppBar(title: const Text('开播申请审批')),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      key: const Key('livestream-requests-server-id'),
                      controller: _serverId,
                      decoration: const InputDecoration(
                        labelText: '服务器 ID（UUIDv7）',
                        isDense: true,
                      ),
                      onSubmitted: (_) => unawaited(_load()),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    key: const Key('livestream-requests-load'),
                    onPressed: _loading ? null : () => unawaited(_load()),
                    child: Text(_loading ? '加载中…' : '加载申请'),
                  ),
                ],
              ),
            ),
            if (_busy) const LinearProgressIndicator(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(
                  _error!,
                  key: const Key('livestream-requests-error'),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            if (_loaded && _items.isEmpty)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  '暂无开播申请',
                  key: Key('livestream-requests-empty'),
                ),
              ),
            Expanded(
              child: ListView.builder(
                itemCount: _items.length + (_hasMore ? 1 : 0),
                itemBuilder: (BuildContext context, int index) {
                  if (index == _items.length) {
                    return Padding(
                      padding: const EdgeInsets.all(16),
                      child: OutlinedButton(
                        key: const Key('livestream-requests-load-more'),
                        onPressed:
                            _loadingMore ? null : () => unawaited(_loadMore()),
                        child: Text(_loadingMore ? '加载中…' : '加载更多'),
                      ),
                    );
                  }
                  final LivestreamRequest request = _items[index];
                  final bool pending =
                      request.status == LivestreamRequestStatus.pending;
                  return ListTile(
                    key: Key('livestream-request-${request.requestId}'),
                    title: Text(request.title),
                    subtitle: Text(
                      <String>[
                        request.status.wireValue,
                        '频道 ${request.channelId}',
                        formatDateTime(request.createdAt),
                        if (request.reason != null) '理由：${request.reason}',
                      ].join(' · '),
                    ),
                    isThreeLine: request.reason != null,
                    trailing: pending
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              IconButton(
                                key: Key(
                                  'livestream-request-approve-${request.requestId}',
                                ),
                                tooltip: '批准',
                                onPressed: _busy
                                    ? null
                                    : () => unawaited(
                                          _decide(request, approved: true),
                                        ),
                                icon: const Icon(
                                  Icons.check_circle_outline,
                                  color: Colors.green,
                                ),
                              ),
                              IconButton(
                                key: Key(
                                  'livestream-request-reject-${request.requestId}',
                                ),
                                tooltip: '拒绝',
                                onPressed: _busy
                                    ? null
                                    : () => unawaited(_reject(request)),
                                icon: const Icon(
                                  Icons.cancel_outlined,
                                  color: Colors.redAccent,
                                ),
                              ),
                            ],
                          )
                        : null,
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}