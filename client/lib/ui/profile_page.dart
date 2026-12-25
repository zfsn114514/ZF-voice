/// 个人资料查看与编辑（`If-Match` 乐观并发，412 冲突提示并刷新）。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/profile_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';
import 'package:zfvoice_client/ui/widgets/async_section.dart';

class ProfilePage extends StatefulWidget {
  const ProfilePage({
    super.key,
    required this.session,
    required this.controller,
  });

  final AppSessionController session;
  final ProfileController controller;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  final TextEditingController _displayName = TextEditingController();
  final TextEditingController _bio = TextEditingController();
  final TextEditingController _statusMessage = TextEditingController();

  int _loadedVersion = -1;

  @override
  void dispose() {
    _displayName.dispose();
    _bio.dispose();
    _statusMessage.dispose();
    super.dispose();
  }

  void _syncFields(UserProfile profile) {
    if (_loadedVersion == profile.version) {
      return;
    }
    _loadedVersion = profile.version;
    _displayName.text = profile.displayName;
    _bio.text = profile.bio ?? '';
    _statusMessage.text = profile.statusMessage ?? '';
  }

  Future<void> _save() async {
    final bool ok = await widget.controller.update(
      displayName: _displayName.text.trim(),
      bio: _bio.text,
      statusMessage: _statusMessage.text,
    );
    if (!mounted) {
      return;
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
              if (profile != null) ...<Widget>[
                Text('用户 ID：${profile.userId}'),
                Text('资料版本：${profile.version}'),
                const SizedBox(height: 12),
              ],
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
              if (widget.controller.conflict)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '检测到版本冲突（412），已刷新为最新版本。',
                    key: const Key('profile-conflict'),
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              if (widget.controller.errorText != null &&
                  widget.controller.status == ViewStatus.ready)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    widget.controller.errorText!,
                    key: const Key('profile-action-error'),
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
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
            ],
          ),
        );
      },
    );
  }
}
