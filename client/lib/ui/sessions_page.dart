/// 登录会话管理：列出当前账户的会话设备，并撤销其他设备。
library;

import 'dart:async';

import 'package:flutter/material.dart' hide Page;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';

class SessionsPage extends StatefulWidget {
  const SessionsPage({super.key, required this.session});

  final AppSessionController session;

  @override
  State<SessionsPage> createState() => _SessionsPageState();
}

class _SessionsPageState extends State<SessionsPage> {
  final List<Session> _sessions = <Session>[];
  final Set<String> _revoking = <String>{};

  bool _loading = false;
  bool _loadingMore = false;
  bool _hasMore = false;
  String? _nextCursor;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  String? get _currentSessionId => widget.session.session?.session.sessionId;

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final Result<Page<Session>> result =
        await widget.session.client.auth.listSessions(limit: 50);
    if (!mounted) {
      return;
    }
    result.when(
      success: (Page<Session> page) {
        setState(() {
          _sessions
            ..clear()
            ..addAll(page.items);
          _nextCursor = page.nextCursor;
          _hasMore = page.hasMore;
          _loading = false;
        });
      },
      failure: (AppError error) {
        setState(() {
          _error = error.safeMessage;
          _loading = false;
        });
      },
    );
  }

  Future<void> _loadMore() async {
    final String? cursor = _nextCursor;
    if (cursor == null || _loadingMore || _loading) {
      return;
    }
    setState(() => _loadingMore = true);
    final Result<Page<Session>> result =
        await widget.session.client.auth.listSessions(
      cursor: cursor,
      limit: 50,
    );
    if (!mounted) {
      return;
    }
    result.when(
      success: (Page<Session> page) {
        setState(() {
          _sessions.addAll(page.items);
          _nextCursor = page.nextCursor;
          _hasMore = page.hasMore;
          _loadingMore = false;
        });
      },
      failure: (AppError error) {
        setState(() {
          _error = error.safeMessage;
          _loadingMore = false;
        });
      },
    );
  }

  Future<void> _revoke(Session session) async {
    final String label = session.deviceLabel ?? '未知设备';
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('撤销登录会话'),
        content: Text('将撤销「$label」的登录状态，该设备需要重新登录。'),
        actions: <Widget>[
          TextButton(
            key: const Key('session-revoke-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('session-revoke-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('撤销'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _revoking.add(session.sessionId);
      _error = null;
    });
    final Result<void> result =
        await widget.session.client.auth.revokeSession(session.sessionId);
    if (!mounted) {
      return;
    }
    setState(() => _revoking.remove(session.sessionId));
    result.when(
      success: (Object? _) {
        setState(
          () => _sessions.removeWhere(
            (Session item) => item.sessionId == session.sessionId,
          ),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已撤销「$label」的登录会话')),
        );
      },
      failure: (AppError error) {
        setState(() => _error = error.safeMessage);
      },
    );
  }

  String _format(DateTime? value) {
    if (value == null) {
      return '—';
    }
    final DateTime local = value.toLocal();
    String two(int part) => part.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('登录会话'),
        actions: <Widget>[
          IconButton(
            key: const Key('sessions-refresh'),
            tooltip: '刷新',
            onPressed: _loading ? null : () => unawaited(_load()),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading && _sessions.isEmpty) {
      return const Center(
        key: Key('sessions-loading'),
        child: CircularProgressIndicator(),
      );
    }
    if (_error != null && _sessions.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(_error!),
            const SizedBox(height: 12),
            OutlinedButton(
              key: const Key('sessions-retry'),
              onPressed: () => unawaited(_load()),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (_sessions.isEmpty) {
      return const Center(
        key: Key('sessions-empty'),
        child: Text('暂无登录会话'),
      );
    }
    return ListView(
      key: const Key('sessions-list'),
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              _error!,
              key: const Key('sessions-error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        for (final Session session in _sessions)
          Card(
            key: Key('session-${session.sessionId}'),
            child: ListTile(
              leading: Icon(
                session.sessionId == _currentSessionId
                    ? Icons.computer
                    : Icons.devices_other,
              ),
              title: Row(
                children: <Widget>[
                  Flexible(
                    child: Text(
                      session.deviceLabel ?? '未知设备',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (session.sessionId == _currentSessionId) ...<Widget>[
                    const SizedBox(width: 8),
                    const Chip(label: Text('当前设备')),
                  ],
                ],
              ),
              subtitle: Text(
                '创建 ${_format(session.createdAt)} · '
                '最近 ${_format(session.lastSeenAt)}\n'
                '到期 ${_format(session.expiresAt)}',
              ),
              isThreeLine: true,
              trailing: session.revokedAt != null
                  ? const Text('已撤销')
                  : session.sessionId == _currentSessionId
                      ? null
                      : TextButton(
                          key: Key('session-revoke-${session.sessionId}'),
                          onPressed: _revoking.contains(session.sessionId)
                              ? null
                              : () => unawaited(_revoke(session)),
                          child: _revoking.contains(session.sessionId)
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child:
                                      CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Text('撤销'),
                        ),
            ),
          ),
        if (_loadingMore)
          const Padding(
            padding: EdgeInsets.all(12),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_hasMore)
          Padding(
            padding: const EdgeInsets.all(8),
            child: OutlinedButton(
              key: const Key('sessions-load-more'),
              onPressed: () => unawaited(_loadMore()),
              child: const Text('加载更多'),
            ),
          ),
      ],
    );
  }
}
