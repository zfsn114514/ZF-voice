/// 个人资料查看与编辑（`If-Match` 乐观并发，412 冲突提示并刷新）。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/update/update_checker.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/appearance_controller.dart';
import 'package:zfvoice_client/state/profile_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';
import 'package:zfvoice_client/ui/oauth_identities_page.dart';
import 'package:zfvoice_client/ui/settings_page.dart';
import 'package:zfvoice_client/ui/sessions_page.dart';
import 'package:zfvoice_client/ui/widgets/async_section.dart';

class ProfilePage extends StatefulWidget {
  const ProfilePage({
    super.key,
    required this.session,
    required this.controller,
    this.appearance,
  });

  final AppSessionController session;
  final ProfileController controller;
  final AppearanceController? appearance;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  final TextEditingController _displayName = TextEditingController();
  final TextEditingController _avatarUrl = TextEditingController();
  final TextEditingController _bio = TextEditingController();
  final TextEditingController _statusMessage = TextEditingController();
  final TextEditingController _currentPassword = TextEditingController();
  final TextEditingController _newPassword = TextEditingController();
  final TextEditingController _confirmPassword = TextEditingController();

  bool _passwordBusy = false;
  String? _passwordError;
  bool _deleteBusy = false;
  String? _deleteError;
  String? _formError;
  String? _avatarError;

  int _loadedVersion = -1;

  @override
  void dispose() {
    _displayName.dispose();
    _avatarUrl.dispose();
    _bio.dispose();
    _statusMessage.dispose();
    _currentPassword.dispose();
    _newPassword.dispose();
    _confirmPassword.dispose();
    super.dispose();
  }

  void _syncFields(UserProfile profile) {
    if (_loadedVersion == profile.version) {
      return;
    }
    _loadedVersion = profile.version;
    _displayName.text = profile.displayName;
    _avatarUrl.text = profile.avatarUrl ?? '';
    _bio.text = profile.bio ?? '';
    _statusMessage.text = profile.statusMessage ?? '';
  }

  bool _isHttpsUrl(String value) {
    final Uri? uri = Uri.tryParse(value);
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty;
  }

  Future<void> _save() async {
    final String displayName = _displayName.text.trim();
    final String avatar = _avatarUrl.text.trim();
    final String bio = _bio.text;
    final String status = _statusMessage.text;
    String? avatarError;
    String? formError;
    if (displayName.isEmpty) {
      formError = '显示名不能为空';
    } else if (displayName.length > 64) {
      formError = '显示名不能超过 64 个字符';
    } else if (bio.length > 280) {
      formError = '简介不能超过 280 个字符';
    } else if (status.length > 120) {
      formError = '状态消息不能超过 120 个字符';
    } else if (avatar.isNotEmpty && !_isHttpsUrl(avatar)) {
      avatarError = '头像 URL 需以 https:// 开头';
    }
    if (avatarError != null || formError != null) {
      setState(() {
        _avatarError = avatarError;
        _formError = formError;
      });
      return;
    }
    if (_avatarError != null || _formError != null) {
      setState(() {
        _avatarError = null;
        _formError = null;
      });
    }
    final bool ok = await widget.controller.update(
      displayName: displayName,
      avatarUrl: avatar,
      bio: bio,
      statusMessage: status,
    );
    if (!mounted) {
      return;
    }
    if (ok) {
      setState(() {
        _avatarError = null;
        _formError = null;
      });
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? '资料已更新'
              : (widget.controller.conflict
                  ? '资料已被他人修改，已刷新为最新版本，请重新提交'
                  : '资料更新失败'),
        ),
      ),
    );
  }

  Future<void> _deleteAccount() async {
    final String username = widget.session.session?.user.username ?? '';
    String typed = '';
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialogState) {
          final bool matches = typed.trim() == username;
          return AlertDialog(
            title: const Text('删除账户'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text('账户资料、第三方绑定与所有登录会话将被清除，且无法恢复。'),
                const SizedBox(height: 12),
                Text('请输入用户名「$username」确认：'),
                TextField(
                  key: const Key('delete-account-confirm-input'),
                  autofocus: true,
                  onChanged: (String value) =>
                      setDialogState(() => typed = value),
                  decoration: const InputDecoration(hintText: '用户名'),
                ),
              ],
            ),
            actions: <Widget>[
              TextButton(
                key: const Key('delete-account-cancel'),
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('delete-account-confirm'),
                onPressed: matches
                    ? () => Navigator.of(dialogContext).pop(true)
                    : null,
                child: const Text('永久删除'),
              ),
            ],
          );
        },
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _deleteBusy = true;
      _deleteError = null;
    });
    final Result<void> result =
        await widget.session.client.auth.deleteAccount();
    if (!mounted) {
      return;
    }
    if (result is ResultSuccess<void>) {
      widget.session.refreshSession();
      return;
    }
    setState(() {
      _deleteBusy = false;
      _deleteError =
          result is ResultFailure<void> ? result.error.message : '删除账户失败';
    });
  }

  Future<void> _changePassword() async {
    final String current = _currentPassword.text;
    final String next = _newPassword.text;
    final String confirm = _confirmPassword.text;
    if (current.isEmpty) {
      setState(() => _passwordError = '请输入当前密码');
      return;
    }
    if (next.length < Contract.minPasswordLength) {
      setState(
        () => _passwordError = '新密码至少 ${Contract.minPasswordLength} 个字符',
      );
      return;
    }
    if (next.length > Contract.maxPasswordLength) {
      setState(
        () => _passwordError = '新密码不能超过 ${Contract.maxPasswordLength} 个字符',
      );
      return;
    }
    if (next != confirm) {
      setState(() => _passwordError = '两次输入的新密码不一致');
      return;
    }
    if (next == current) {
      setState(() => _passwordError = '新密码不能与当前密码相同');
      return;
    }
    setState(() {
      _passwordBusy = true;
      _passwordError = null;
    });
    final Result<void> result = await widget.session.client.auth.changePassword(
      ChangePasswordRequest(
        currentPassword: current,
        newPassword: next,
      ),
    );
    if (!mounted) {
      return;
    }
    result.when(
      success: (Object? _) {
        _currentPassword.clear();
        _newPassword.clear();
        _confirmPassword.clear();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('密码已修改，其他设备会话已退出')),
        );
      },
      failure: (AppError error) {
        _passwordError = error.safeMessage;
      },
    );
    setState(() => _passwordBusy = false);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (BuildContext context, _) {
        final UserProfile? profile = widget.controller.profile;
        if (profile != null) {
          _syncFields(profile);
        }
        return AsyncSection(
          status: widget.controller.status,
          errorText: widget.controller.errorText,
          onRetry: () => unawaited(widget.controller.load()),
          emptyText: '暂无资料',
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: <Widget>[
              OutlinedButton.icon(
                key: const Key('open-settings-button'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) => SettingsPage(
                      appearance: widget.appearance,
                      session: widget.session,
                      updateChecker: UpdateChecker(
                        transport: IoApiTransport(),
                      ),
                    ),
                  ),
                ),
                icon: const Icon(Icons.settings_outlined),
                label: const Text('打开设置'),
              ),
              const SizedBox(height: 12),
              if (profile != null) ...<Widget>[
                Text('用户 ID：${profile.userId}'),
                Text('资料版本：${profile.version}'),
                const SizedBox(height: 12),
              ],
              TextField(
                key: const Key('profile-avatar-url'),
                controller: _avatarUrl,
                keyboardType: TextInputType.url,
                onChanged: (_) {
                  if (_avatarError != null) {
                    setState(() => _avatarError = null);
                  }
                },
                decoration: InputDecoration(
                  labelText: '头像 URL（可留空清除）',
                  hintText: 'https://…',
                  errorText: _avatarError,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('profile-display-name'),
                controller: _displayName,
                decoration: const InputDecoration(
                  labelText: '显示名（1..64）',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('profile-bio'),
                controller: _bio,
                maxLines: 3,
                decoration: const InputDecoration(labelText: '简介（≤280）'),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('profile-status-message'),
                controller: _statusMessage,
                decoration: const InputDecoration(labelText: '状态消息（≤120）'),
              ),
              const SizedBox(height: 16),
              if (_formError != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    _formError!,
                    key: const Key('profile-form-error'),
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              if (widget.controller.conflict)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '检测到版本冲突（412），已刷新为最新版本。',
                    key: const Key('profile-conflict'),
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              if (widget.controller.errorText != null &&
                  widget.controller.status == ViewStatus.ready)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    widget.controller.errorText!,
                    key: const Key('profile-action-error'),
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              FilledButton(
                key: const Key('profile-save-button'),
                onPressed: widget.controller.actionBusy || profile == null
                    ? null
                    : () => unawaited(_save()),
                child: const Text('保存资料'),
              ),
              if (widget.controller.actionBusy)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: LinearProgressIndicator(),
                ),
              const Divider(height: 40),
              Text('账户安全', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(
                '修改密码后，其他设备上的登录会话会被撤销；当前设备保持登录。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const Key('open-sessions-button'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) =>
                        SessionsPage(session: widget.session),
                  ),
                ),
                icon: const Icon(Icons.devices_outlined),
                label: const Text('管理登录会话'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const Key('open-oauth-identities-button'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) =>
                        OAuthIdentitiesPage(session: widget.session),
                  ),
                ),
                icon: const Icon(Icons.link),
                label: const Text('第三方账号'),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('profile-current-password'),
                controller: _currentPassword,
                obscureText: true,
                decoration: const InputDecoration(labelText: '当前密码'),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('profile-new-password'),
                controller: _newPassword,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: '新密码（至少 ${Contract.minPasswordLength} 个字符）',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const Key('profile-confirm-password'),
                controller: _confirmPassword,
                obscureText: true,
                decoration: const InputDecoration(labelText: '再次输入新密码'),
              ),
              if (_passwordError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _passwordError!,
                    key: const Key('profile-password-error'),
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              const SizedBox(height: 12),
              FilledButton.tonal(
                key: const Key('profile-change-password'),
                onPressed:
                    _passwordBusy ? null : () => unawaited(_changePassword()),
                child: Text(_passwordBusy ? '正在修改…' : '修改密码'),
              ),
              const Divider(height: 40),
              Text(
                '危险操作',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
              ),
              const SizedBox(height: 4),
              Text(
                '删除账户后无法恢复，所有登录会话与第三方绑定都会失效。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const Key('profile-delete-account'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                onPressed:
                    _deleteBusy ? null : () => unawaited(_deleteAccount()),
                icon: const Icon(Icons.delete_forever_outlined),
                label: Text(_deleteBusy ? '正在删除…' : '删除账户'),
              ),
              if (_deleteError != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _deleteError!,
                    key: const Key('profile-delete-error'),
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
