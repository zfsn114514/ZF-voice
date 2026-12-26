/// 第三方账号绑定管理：列出已关联的 OAuth 身份并撤销绑定。
library;

import 'dart:async';

import 'package:flutter/material.dart' hide Page;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/oauth_dialog.dart';

class OAuthIdentitiesPage extends StatefulWidget {
  const OAuthIdentitiesPage({super.key, required this.session});

  final AppSessionController session;

  @override
  State<OAuthIdentitiesPage> createState() => _OAuthIdentitiesPageState();
}

class _OAuthIdentitiesPageState extends State<OAuthIdentitiesPage> {
  final List<OAuthIdentity> _identities = <OAuthIdentity>[];
  final Set<OAuthProvider> _unlinking = <OAuthProvider>{};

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

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final Result<Page<OAuthIdentity>> result =
        await widget.session.client.oauth.listIdentities(limit: 50);
    if (!mounted) {
      return;
    }
    result.when(
      success: (Page<OAuthIdentity> page) {
        setState(() {
          _identities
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
    final Result<Page<OAuthIdentity>> result =
        await widget.session.client.oauth.listIdentities(
      cursor: cursor,
      limit: 50,
    );
    if (!mounted) {
      return;
    }
    result.when(
      success: (Page<OAuthIdentity> page) {
        setState(() {
          _identities.addAll(page.items);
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

  String _providerLabel(OAuthProvider provider) {
    switch (provider) {
      case OAuthProvider.google:
        return 'Google';
      case OAuthProvider.github:
        return 'GitHub';
      case OAuthProvider.steam:
        return 'Steam';
      case OAuthProvider.unknown:
        return '未知平台';
    }
  }

  String _format(DateTime value) {
    final DateTime local = value.toLocal();
    String two(int part) => part.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  Future<void> _unlink(OAuthIdentity identity) async {
    final String label = _providerLabel(identity.provider);
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('解绑第三方账号'),
        content: Text(
          '解绑后「$label」将无法用于登录当前账户；'
          '如果这是唯一登录方式，服务端会拒绝。确定继续吗？',
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('identity-unlink-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('identity-unlink-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('解绑'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _unlinking.add(identity.provider);
      _error = null;
    });
    final Result<void> result =
        await widget.session.client.oauth.unlink(identity.provider);
    if (!mounted) {
      return;
    }
    setState(() => _unlinking.remove(identity.provider));
    result.when(
      success: (Object? _) {
        setState(
          () => _identities.removeWhere(
            (OAuthIdentity item) => item.provider == identity.provider,
          ),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已解绑「$label」')),
        );
      },
      failure: (AppError error) {
        setState(() => _error = error.safeMessage);
      },
    );
  }

  Future<void> _link() async {
    final bool? linked = await OAuthDialog.show(
      context,
      client: widget.session.client,
      session: widget.session,
      linkMode: true,
    );
    if (linked == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已关联第三方账号')),
      );
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('第三方账号'),
        actions: <Widget>[
          IconButton(
            key: const Key('identities-link'),
            tooltip: '关联账号',
            onPressed: _loading ? null : () => unawaited(_link()),
            icon: const Icon(Icons.add_link),
          ),
          IconButton(
            key: const Key('identities-refresh'),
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
    if (_loading && _identities.isEmpty) {
      return const Center(
        key: Key('identities-loading'),
        child: CircularProgressIndicator(),
      );
    }
    if (_error != null && _identities.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(_error!),
            const SizedBox(height: 12),
            OutlinedButton(
              key: const Key('identities-retry'),
              onPressed: () => unawaited(_load()),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    return ListView(
      key: const Key('identities-list'),
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Text(
          '已关联的第三方账号可用于登录。解绑前请确认仍可通过密码或其他方式登录。',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 12),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              _error!,
              key: const Key('identities-error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        if (_identities.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 32),
            child: Center(
              key: const Key('identities-empty'),
              child: Text('尚未关联任何第三方账号'),
            ),
          ),
        for (final OAuthIdentity identity in _identities)
          Card(
            key: Key('identity-${identity.provider.wireValue}'),
            child: ListTile(
              leading: const Icon(Icons.link),
              title: Text(_providerLabel(identity.provider)),
              subtitle: Text(
                '账号标识 ${identity.providerSubject}\n'
                '关联于 ${_format(identity.linkedAt)}',
              ),
              isThreeLine: true,
              trailing: TextButton(
                key: Key('identity-unlink-${identity.provider.wireValue}'),
                onPressed: _unlinking.contains(identity.provider)
                    ? null
                    : () => unawaited(_unlink(identity)),
                child: _unlinking.contains(identity.provider)
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('解绑'),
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
              key: const Key('identities-load-more'),
              onPressed: () => unawaited(_loadMore()),
              child: const Text('加载更多'),
            ),
          ),
      ],
    );
  }
}
