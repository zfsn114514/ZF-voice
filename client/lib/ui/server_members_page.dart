/// 服务器成员管理：角色调整、禁言、封禁、解除与踢出。
///
/// 权限由控制平面校验；客户端对 `forbidden` 等错误如实展示，不隐藏服务端拒绝。
library;

import 'dart:async';

import 'package:flutter/material.dart' hide Page;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';

enum _MemberAction { promote, demote, mute, unmute, ban, unban, kick }

enum _MemberFilter { all, admins, members, banned }

class ServerMembersPage extends StatefulWidget {
  const ServerMembersPage({
    super.key,
    required this.session,
    required this.serverId,
    required this.serverName,
  });

  final AppSessionController session;
  final String serverId;
  final String serverName;

  @override
  State<ServerMembersPage> createState() => _ServerMembersPageState();
}

class _ServerMembersPageState extends State<ServerMembersPage> {
  final List<Member> _members = <Member>[];
  String _query = '';
  _MemberFilter _filter = _MemberFilter.all;
  String? _nextCursor;
  bool _hasMore = false;
  bool _loading = true;
  bool _loadingMore = false;
  bool _busy = false;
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
    final Result<Page<Member>> result =
        await widget.session.client.servers.listMembers(
      widget.serverId,
      limit: 50,
    );
    if (!mounted) {
      return;
    }
    result.when(
      success: (Page<Member> page) {
        setState(() {
          _members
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
    if (cursor == null || _loadingMore || _busy) {
      return;
    }
    setState(() => _loadingMore = true);
    final Result<Page<Member>> result =
        await widget.session.client.servers.listMembers(
      widget.serverId,
      cursor: cursor,
      limit: 50,
    );
    if (!mounted) {
      return;
    }
    setState(() => _loadingMore = false);
    result.when(
      success: (Page<Member> page) {
        setState(() {
          _members.addAll(page.items);
          _nextCursor = page.nextCursor;
          _hasMore = page.hasMore;
        });
      },
      failure: (AppError error) => _showError(error),
    );
  }

  void _showError(AppError error) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(error.safeMessage)),
    );
  }

  void _showMessage(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<bool> _confirm(String title, String message) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('member-action-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    return confirmed ?? false;
  }

  Future<void> _perform(_MemberAction action, Member member) async {
    if (_busy) {
      return;
    }
    final String label = member.nickname ?? member.userId;
    final String? confirmTitle = switch (action) {
      _MemberAction.promote => '设为管理员',
      _MemberAction.demote => '取消管理员',
      _MemberAction.ban => '封禁成员',
      _MemberAction.kick => '踢出成员',
      _ => null,
    };
    if (confirmTitle != null) {
      final String message = switch (action) {
        _MemberAction.promote => '确定将 $label 设为服务器管理员？',
        _MemberAction.demote => '确定取消 $label 的管理员角色？',
        _MemberAction.ban => '确定永久封禁 $label？',
        _MemberAction.kick => '确定将 $label 踢出服务器？',
        _ => '',
      };
      if (!await _confirm(confirmTitle, message)) {
        return;
      }
    }
    if (!mounted) {
      return;
    }
    setState(() => _busy = true);
    Result<dynamic> result;
    switch (action) {
      case _MemberAction.promote:
        result = await widget.session.client.servers.setMemberRole(
          widget.serverId,
          member.userId,
          ServerRole.admin,
        );
      case _MemberAction.demote:
        result = await widget.session.client.servers.setMemberRole(
          widget.serverId,
          member.userId,
          ServerRole.member,
        );
      case _MemberAction.mute:
        result = await widget.session.client.servers.createMute(
          widget.serverId,
          ModerationRequest(
            userId: member.userId,
            expiresAt: Present<DateTime?>(
              DateTime.now().toUtc().add(const Duration(minutes: 10)),
            ),
          ),
        );
      case _MemberAction.unmute:
        result = await widget.session.client.servers.revokeMute(
          widget.serverId,
          member.userId,
        );
      case _MemberAction.ban:
        result = await widget.session.client.servers.createBan(
          widget.serverId,
          ModerationRequest(userId: member.userId),
        );
      case _MemberAction.unban:
        result = await widget.session.client.servers.revokeBan(
          widget.serverId,
          member.userId,
        );
      case _MemberAction.kick:
        result = await widget.session.client.servers.kickMember(
          widget.serverId,
          member.userId,
        );
    }
    if (!mounted) {
      return;
    }
    setState(() => _busy = false);
    result.when(
      success: (dynamic value) {
        if (action == _MemberAction.promote || action == _MemberAction.demote) {
          final Member? updated = value is Member ? value : null;
          if (updated != null) {
            final int index = _members.indexWhere(
              (Member item) => item.userId == updated.userId,
            );
            if (index >= 0) {
              setState(() => _members[index] = updated);
            }
          }
          _showMessage('角色已更新');
          return;
        }
        if (action == _MemberAction.kick) {
          setState(() {
            _members.removeWhere((Member item) => item.userId == member.userId);
          });
          _showMessage('已踢出成员');
          return;
        }
        _showMessage(switch (action) {
          _MemberAction.mute => '已禁言 10 分钟',
          _MemberAction.unmute => '已解除禁言',
          _MemberAction.ban => '已封禁',
          _MemberAction.unban => '已解除封禁',
          _ => '操作成功',
        });
        unawaited(_load());
      },
      failure: _showError,
    );
  }

  Widget _filterChip({
    required String key,
    required String label,
    required _MemberFilter value,
  }) {
    return ChoiceChip(
      key: Key(key),
      label: Text(label),
      selected: _filter == value,
      onSelected: (_) => setState(() => _filter = value),
    );
  }

  /// 查看成员的公开资料；不展示登录邮箱等私有字段。
  Future<void> _showProfile(Member member) async {
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: const Key('member-profile-dialog'),
        title: const Text('成员资料'),
        content: SizedBox(
          width: 420,
          child: FutureBuilder<Result<UserProfile>>(
            future: widget.session.client.profile.get(member.userId),
            builder: (
              BuildContext context,
              AsyncSnapshot<Result<UserProfile>> snapshot,
            ) {
              if (!snapshot.hasData) {
                return const SizedBox(
                  height: 96,
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              final Result<UserProfile> result = snapshot.data!;
              if (result is ResultFailure<UserProfile>) {
                return Text(
                  '加载资料失败：${result.error.safeMessage}',
                  key: const Key('member-profile-error'),
                );
              }
              final UserProfile profile =
                  (result as ResultSuccess<UserProfile>).value;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    profile.displayName,
                    key: const Key('member-profile-name'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '用户 ID：${profile.userId}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (profile.statusMessage != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text('状态：${profile.statusMessage}'),
                  ],
                  if (profile.bio != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(profile.bio!),
                  ],
                  const SizedBox(height: 8),
                  Text(
                    '资料版本：${profile.version}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              );
            },
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('member-profile-close'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final String query = _query.trim().toLowerCase();
    final DateTime now = DateTime.now();
    bool matchesFilter(Member member) {
      switch (_filter) {
        case _MemberFilter.all:
          return true;
        case _MemberFilter.admins:
          return member.role == ServerRole.owner ||
              member.role == ServerRole.admin;
        case _MemberFilter.members:
          return member.role == ServerRole.member ||
              member.role == ServerRole.guest;
        case _MemberFilter.banned:
          return member.bannedUntil?.isAfter(now) ?? false;
      }
    }

    final List<Member> visibleMembers = <Member>[
      for (final Member member in _members)
        if (matchesFilter(member) &&
            (query.isEmpty ||
                (member.nickname ?? '').toLowerCase().contains(query) ||
                member.userId.toLowerCase().contains(query)))
          member,
    ];
    return Scaffold(
      key: const Key('server-members-page'),
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text('成员管理'),
            Text(
              widget.serverName,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _error != null
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(
                              _error!,
                              key: const Key('server-members-error'),
                              style: TextStyle(color: colors.error),
                            ),
                            const SizedBox(height: 12),
                            OutlinedButton(
                              key: const Key('server-members-retry'),
                              onPressed: () => unawaited(_load()),
                              child: const Text('重试'),
                            ),
                          ],
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(
                              '角色调整、禁言、封禁与踢出由服务端校验权限；'
                              '禁言默认 10 分钟，封禁为永久，可在此解除。',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: colors.onSurfaceVariant),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: TextField(
                              key: const Key('server-members-search'),
                              decoration: const InputDecoration(
                                hintText: '搜索昵称或用户 ID',
                                prefixIcon: Icon(Icons.search),
                                isDense: true,
                              ),
                              onChanged: (String value) =>
                                  setState(() => _query = value),
                            ),
                          ),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              children: <Widget>[
                                _filterChip(
                                  key: 'server-members-filter-all',
                                  label: '全部',
                                  value: _MemberFilter.all,
                                ),
                                const SizedBox(width: 8),
                                _filterChip(
                                  key: 'server-members-filter-admins',
                                  label: '管理员',
                                  value: _MemberFilter.admins,
                                ),
                                const SizedBox(width: 8),
                                _filterChip(
                                  key: 'server-members-filter-members',
                                  label: '成员',
                                  value: _MemberFilter.members,
                                ),
                                const SizedBox(width: 8),
                                _filterChip(
                                  key: 'server-members-filter-banned',
                                  label: '封禁中',
                                  value: _MemberFilter.banned,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                          if (_members.isNotEmpty && visibleMembers.isEmpty)
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 24),
                              child: Center(
                                child: Text(
                                  '没有匹配的成员',
                                  key: Key('server-members-no-match'),
                                ),
                              ),
                            ),
                          if (visibleMembers.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: Text(
                                '匹配 ${visibleMembers.length} / ${_members.length}',
                                key: const Key('server-members-count'),
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ),
                          if (_members.isEmpty)
                            const Padding(
                              padding: EdgeInsets.symmetric(vertical: 24),
                              child: Center(child: Text('暂无成员')),
                            ),
                          for (final Member member in visibleMembers)
                            _MemberTile(
                              member: member,
                              busy: _busy,
                              onTap: () => unawaited(_showProfile(member)),
                              onAction: (_MemberAction action) =>
                                  unawaited(_perform(action, member)),
                            ),
                          if (_hasMore)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: OutlinedButton(
                                key: const Key('server-members-load-more'),
                                onPressed: _loadingMore
                                    ? null
                                    : () => unawaited(_loadMore()),
                                child: Text(_loadingMore ? '加载中…' : '加载更多'),
                              ),
                            ),
                        ],
                      ),
          ),
        ),
      ),
    );
  }
}

class _MemberTile extends StatelessWidget {
  const _MemberTile({
    required this.member,
    required this.busy,
    required this.onTap,
    required this.onAction,
  });

  final Member member;
  final bool busy;
  final VoidCallback onTap;
  final ValueChanged<_MemberAction> onAction;

  bool get _muted =>
      member.mutedUntil != null && member.mutedUntil!.isAfter(DateTime.now());

  bool get _banned =>
      member.bannedUntil != null && member.bannedUntil!.isAfter(DateTime.now());

  String get _roleLabel => switch (member.role) {
        ServerRole.owner => '服主',
        ServerRole.admin => '管理员',
        ServerRole.member => '成员',
        ServerRole.guest => '访客',
        ServerRole.unknown => '未知角色',
      };

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final bool canManage = member.role != ServerRole.owner;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        onTap: onTap,
        leading: const CircleAvatar(child: Icon(Icons.person_outline)),
        title: Text(member.nickname ?? member.userId),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(_roleLabel),
            if (member.nickname != null)
              Text(
                member.userId,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            if (_muted || _banned)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Wrap(
                  spacing: 6,
                  children: <Widget>[
                    if (_banned)
                      Chip(
                        label: const Text('已封禁'),
                        visualDensity: VisualDensity.compact,
                        backgroundColor: colors.errorContainer,
                      ),
                    if (_muted)
                      const Chip(
                        label: Text('已禁言'),
                        visualDensity: VisualDensity.compact,
                      ),
                  ],
                ),
              ),
          ],
        ),
        trailing: canManage
            ? PopupMenuButton<_MemberAction>(
                key: Key('member-menu-${member.userId}'),
                enabled: !busy,
                tooltip: '成员操作',
                onSelected: onAction,
                itemBuilder: (BuildContext context) =>
                    <PopupMenuEntry<_MemberAction>>[
                  if (member.role == ServerRole.member)
                    const PopupMenuItem<_MemberAction>(
                      value: _MemberAction.promote,
                      child: Text('设为管理员'),
                    ),
                  if (member.role == ServerRole.admin)
                    const PopupMenuItem<_MemberAction>(
                      value: _MemberAction.demote,
                      child: Text('取消管理员'),
                    ),
                  if (!_muted)
                    const PopupMenuItem<_MemberAction>(
                      value: _MemberAction.mute,
                      child: Text('禁言 10 分钟'),
                    )
                  else
                    const PopupMenuItem<_MemberAction>(
                      value: _MemberAction.unmute,
                      child: Text('解除禁言'),
                    ),
                  if (!_banned)
                    const PopupMenuItem<_MemberAction>(
                      value: _MemberAction.ban,
                      child: Text('封禁'),
                    )
                  else
                    const PopupMenuItem<_MemberAction>(
                      value: _MemberAction.unban,
                      child: Text('解除封禁'),
                    ),
                  const PopupMenuDivider(),
                  const PopupMenuItem<_MemberAction>(
                    value: _MemberAction.kick,
                    child: Text('踢出成员'),
                  ),
                ],
              )
            : null,
      ),
    );
  }
}
