/// 频道设置：编辑名称/主题/可见性/密码，并维护白名单。
///
/// 权限由控制平面校验：非服主/管理员会在保存或读取白名单时收到 `forbidden`，
/// 页面如实展示错误，不在客户端伪造权限判断。
library;

import 'dart:async';

import 'package:flutter/material.dart' hide Page;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';

/// 频道设置页的返回结果：保存成功或删除成功。
sealed class ChannelSettingsOutcome {
  const ChannelSettingsOutcome();
}

class ChannelSettingsSaved extends ChannelSettingsOutcome {
  const ChannelSettingsSaved(this.channel);

  final Channel channel;
}

class ChannelSettingsDeleted extends ChannelSettingsOutcome {
  const ChannelSettingsDeleted(this.channelId);

  final String channelId;
}

class ChannelSettingsPage extends StatefulWidget {
  const ChannelSettingsPage({
    super.key,
    required this.session,
    required this.channel,
  });

  final AppSessionController session;
  final Channel channel;

  @override
  State<ChannelSettingsPage> createState() => _ChannelSettingsPageState();
}

class _ChannelSettingsPageState extends State<ChannelSettingsPage> {
  late final TextEditingController _name =
      TextEditingController(text: widget.channel.name);
  late final TextEditingController _topic =
      TextEditingController(text: widget.channel.topic ?? '');
  final TextEditingController _password = TextEditingController();
  late final TextEditingController _maxMembers = TextEditingController(
    text: widget.channel.maxMembers?.toString() ?? '',
  );
  final TextEditingController _whitelistInput = TextEditingController();

  late ChannelVisibility _visibility = widget.channel.visibility;
  late bool _whitelistEnabled = widget.channel.whitelistEnabled;
  bool _clearPassword = false;
  bool _saving = false;
  bool _deleting = false;
  String? _error;

  bool _loadingWhitelist = true;
  bool _savingWhitelist = false;
  bool _pickerBusy = false;
  String? _whitelistError;
  final List<String> _userIds = <String>[];

  static final RegExp _uuidV7 = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  @override
  void initState() {
    super.initState();
    unawaited(_loadWhitelist());
  }

  @override
  void dispose() {
    _name.dispose();
    _topic.dispose();
    _password.dispose();
    _maxMembers.dispose();
    _whitelistInput.dispose();
    super.dispose();
  }

  Future<void> _loadWhitelist() async {
    setState(() {
      _loadingWhitelist = true;
      _whitelistError = null;
    });
    final Result<Whitelist> result =
        await widget.session.client.channels.getWhitelist(
      widget.channel.channelId,
    );
    if (!mounted) {
      return;
    }
    result.when(
      success: (Whitelist value) {
        setState(() {
          _userIds
            ..clear()
            ..addAll(value.userIds);
          _loadingWhitelist = false;
        });
      },
      failure: (AppError error) {
        setState(() {
          _whitelistError = error.safeMessage;
          _loadingWhitelist = false;
        });
      },
    );
  }

  Future<void> _save() async {
    final String name = _name.text.trim();
    final String topic = _topic.text.trim();
    if (name.isEmpty || name.length > 64) {
      setState(() => _error = '频道名称需为 1..64 个字符');
      return;
    }
    if (topic.length > 280) {
      setState(() => _error = '频道主题不能超过 280 个字符');
      return;
    }
    if (!_clearPassword &&
        _password.text.isNotEmpty &&
        (_password.text.length < 8 || _password.text.length > 128)) {
      setState(() => _error = '频道密码需为 8..128 个字符，留空表示不修改');
      return;
    }
    final String maxText = _maxMembers.text.trim();
    final int? maxMembers = maxText.isEmpty ? null : int.tryParse(maxText);
    if (maxText.isNotEmpty && (maxMembers == null || maxMembers < 1)) {
      setState(() => _error = '人数上限需为正整数，留空表示不限制');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final Result<Channel> result = await widget.session.client.channels.update(
      widget.channel.channelId,
      ChannelWriteRequest(
        name: name,
        topic: topic.isEmpty ? null : topic,
        visibility: _visibility,
        whitelistEnabled: _whitelistEnabled,
        maxMembers: Present<int?>(maxMembers),
        password: _clearPassword
            ? const Present<String?>(null)
            : (_password.text.isEmpty
                ? null
                : Present<String?>(_password.text)),
      ),
    );
    if (!mounted) {
      return;
    }
    setState(() => _saving = false);
    result.when(
      success: (Channel value) =>
          Navigator.of(context).pop(ChannelSettingsSaved(value)),
      failure: (AppError error) => setState(() => _error = error.safeMessage),
    );
  }

  /// 删除频道：二次确认后调用 DELETE，成功即带结果返回。
  Future<void> _deleteChannel() async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        key: const Key('channel-delete-dialog'),
        title: const Text('删除频道'),
        content: Text(
          '将永久删除「${widget.channel.name}」及其聊天消息，操作不可撤销。',
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('channel-delete-cancel'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('channel-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _deleting = true;
      _error = null;
    });
    final Result<void> result = await widget.session.client.channels.delete(
      widget.channel.channelId,
    );
    if (!mounted) {
      return;
    }
    setState(() => _deleting = false);
    result.when(
      success: (_) => Navigator.of(context).pop(
        ChannelSettingsDeleted(widget.channel.channelId),
      ),
      failure: (AppError error) => setState(() => _error = error.safeMessage),
    );
  }

  void _addWhitelistUser() {
    final String id = _whitelistInput.text.trim().toLowerCase();
    if (!_uuidV7.hasMatch(id)) {
      setState(() => _whitelistError = '请输入合法的 UUIDv7 用户 ID');
      return;
    }
    if (_userIds.contains(id)) {
      setState(() => _whitelistError = '该用户已在白名单中');
      return;
    }
    setState(() {
      _userIds.add(id);
      _whitelistInput.clear();
      _whitelistError = null;
    });
  }

  /// 从服务器成员中选择白名单用户，避免手动抄写 UUID。
  Future<void> _pickWhitelistMember() async {
    if (_pickerBusy) {
      return;
    }
    setState(() => _pickerBusy = true);
    final Result<Page<Member>> result =
        await widget.session.client.servers.listMembers(
      widget.channel.serverId,
      limit: 100,
    );
    if (!mounted) {
      return;
    }
    setState(() => _pickerBusy = false);
    final Page<Member>? page = result.valueOrNull;
    if (page == null) {
      result.when(
        success: (_) {},
        failure: (AppError error) => ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('加载成员失败：${error.safeMessage}')),
        ),
      );
      return;
    }
    final List<Member> candidates = <Member>[
      for (final Member member in page.items)
        if (!_userIds.contains(member.userId)) member,
    ];
    final Member? picked = await showDialog<Member>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('选择成员'),
        content: SizedBox(
          width: 380,
          height: 380,
          child: candidates.isEmpty
              ? const Center(
                  child: Text(
                    '没有可添加的成员',
                    key: Key('whitelist-picker-empty'),
                  ),
                )
              : ListView.builder(
                  itemCount: candidates.length,
                  itemBuilder: (BuildContext context, int index) {
                    final Member member = candidates[index];
                    return ListTile(
                      key: Key('whitelist-member-${member.userId}'),
                      title: Text(member.nickname ?? member.userId),
                      subtitle: Text(
                        member.userId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => Navigator.of(dialogContext).pop(member),
                    );
                  },
                ),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('whitelist-picker-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (picked == null || !mounted) {
      return;
    }
    setState(() {
      _userIds.add(picked.userId);
      _whitelistError = null;
    });
  }

  Future<void> _saveWhitelist() async {
    setState(() {
      _savingWhitelist = true;
      _whitelistError = null;
    });
    final Result<Whitelist> result =
        await widget.session.client.channels.putWhitelist(
      widget.channel.channelId,
      Whitelist(channelId: widget.channel.channelId, userIds: _userIds),
    );
    if (!mounted) {
      return;
    }
    result.when(
      success: (Whitelist value) {
        setState(() {
          _userIds
            ..clear()
            ..addAll(value.userIds);
          _savingWhitelist = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('白名单已保存')),
        );
      },
      failure: (AppError error) {
        setState(() {
          _savingWhitelist = false;
          _whitelistError = error.safeMessage;
        });
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Scaffold(
      key: const Key('channel-settings-page'),
      appBar: AppBar(title: const Text('频道设置')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
              children: <Widget>[
                Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '基本设置',
                          style:
                              Theme.of(context).textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('channel-settings-name'),
                          controller: _name,
                          decoration: const InputDecoration(
                            labelText: '名称（1..64）',
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('channel-settings-topic'),
                          controller: _topic,
                          maxLines: 2,
                          decoration: const InputDecoration(
                            labelText: '主题（可选，≤280；留空保持不变）',
                          ),
                        ),
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('channel-settings-max-members'),
                          controller: _maxMembers,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: '人数上限（可选，正整数；留空不限制）',
                          ),
                        ),
                        const SizedBox(height: 12),
                        DropdownButtonFormField<ChannelVisibility>(
                          key: const Key('channel-settings-visibility'),
                          value: _visibility,
                          decoration: const InputDecoration(labelText: '可见性'),
                          items: const <DropdownMenuItem<ChannelVisibility>>[
                            DropdownMenuItem<ChannelVisibility>(
                              value: ChannelVisibility.public,
                              child: Text('公开'),
                            ),
                            DropdownMenuItem<ChannelVisibility>(
                              value: ChannelVisibility.private,
                              child: Text('私有（白名单）'),
                            ),
                          ],
                          onChanged: (ChannelVisibility? value) {
                            if (value == null) {
                              return;
                            }
                            setState(() {
                              _visibility = value;
                              if (value == ChannelVisibility.private) {
                                _whitelistEnabled = true;
                              }
                            });
                          },
                        ),
                        SwitchListTile(
                          key: const Key('channel-settings-whitelist-enabled'),
                          contentPadding: EdgeInsets.zero,
                          title: const Text('启用白名单'),
                          subtitle: const Text('仅白名单中的用户可以加入'),
                          value: _whitelistEnabled,
                          onChanged: (bool value) =>
                              setState(() => _whitelistEnabled = value),
                        ),
                        const SizedBox(height: 4),
                        TextField(
                          key: const Key('channel-settings-password'),
                          controller: _password,
                          obscureText: true,
                          enabled: !_clearPassword,
                          decoration: InputDecoration(
                            labelText: widget.channel.passwordRequired
                                ? '新频道密码（留空保持不变）'
                                : '设置频道密码（可选，8..128）',
                          ),
                        ),
                        if (widget.channel.passwordRequired)
                          CheckboxListTile(
                            key: const Key('channel-settings-clear-password'),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('清除频道密码'),
                            value: _clearPassword,
                            onChanged: (bool? value) => setState(
                              () => _clearPassword = value ?? false,
                            ),
                          ),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              _error!,
                              key: const Key('channel-settings-error'),
                              style: TextStyle(color: colors.error),
                            ),
                          ),
                        const SizedBox(height: 12),
                        FilledButton(
                          key: const Key('channel-settings-save'),
                          onPressed: _saving ? null : () => unawaited(_save()),
                          child: Text(_saving ? '保存中…' : '保存频道设置'),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                '白名单',
                                style: Theme.of(context)
                                    .textTheme
                                    .titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w600),
                              ),
                            ),
                            IconButton(
                              key: const Key('whitelist-reload'),
                              tooltip: '重新加载白名单',
                              onPressed: _loadingWhitelist
                                  ? null
                                  : () => unawaited(_loadWhitelist()),
                              icon: const Icon(Icons.refresh),
                            ),
                          ],
                        ),
                        Text(
                          '保存时会覆盖现有白名单；仅服主/管理员可操作。',
                          style:
                              Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: colors.onSurfaceVariant,
                                  ),
                        ),
                        const SizedBox(height: 10),
                        if (_loadingWhitelist)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 12),
                            child: LinearProgressIndicator(),
                          )
                        else ...<Widget>[
                          if (_userIds.isEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: Text(
                                '暂无白名单用户',
                                key: const Key('whitelist-empty'),
                                style: Theme.of(context)
                                    .textTheme
                                    .bodyMedium
                                    ?.copyWith(color: colors.onSurfaceVariant),
                              ),
                            ),
                          for (final String userId in _userIds)
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              dense: true,
                              title: SelectableText(userId),
                              trailing: IconButton(
                                key: Key('whitelist-remove-$userId'),
                                tooltip: '移除',
                                onPressed: () =>
                                    setState(() => _userIds.remove(userId)),
                                icon: const Icon(Icons.remove_circle_outline),
                              ),
                            ),
                          const SizedBox(height: 8),
                          Row(
                            children: <Widget>[
                              Expanded(
                                child: TextField(
                                  key: const Key('whitelist-input'),
                                  controller: _whitelistInput,
                                  decoration: const InputDecoration(
                                    labelText: '用户 ID（UUIDv7）',
                                  ),
                                  onSubmitted: (_) => _addWhitelistUser(),
                                ),
                              ),
                              const SizedBox(width: 8),
                              OutlinedButton(
                                key: const Key('whitelist-add-button'),
                                onPressed: _addWhitelistUser,
                                child: const Text('添加'),
                              ),
                            ],
                          ),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              key: const Key('whitelist-pick-member'),
                              onPressed: _pickerBusy
                                  ? null
                                  : () => unawaited(_pickWhitelistMember()),
                              icon: _pickerBusy
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.person_add_alt, size: 18),
                              label: const Text('从成员选择'),
                            ),
                          ),
                        ],
                        if (_whitelistError != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              _whitelistError!,
                              key: const Key('whitelist-error'),
                              style: TextStyle(color: colors.error),
                            ),
                          ),
                        const SizedBox(height: 12),
                        FilledButton.tonal(
                          key: const Key('whitelist-save'),
                          onPressed: _loadingWhitelist || _savingWhitelist
                              ? null
                              : () => unawaited(_saveWhitelist()),
                          child: Text(_savingWhitelist ? '保存中…' : '保存白名单'),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  margin: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: BorderSide(color: colors.error.withOpacity(0.4)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '危险操作',
                          style:
                              Theme.of(context).textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: colors.error,
                                  ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '删除频道会移除该频道的聊天消息与语音频道，且无法恢复。',
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          key: const Key('channel-delete'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: colors.error,
                            side: BorderSide(color: colors.error),
                          ),
                          onPressed: _saving || _deleting
                              ? null
                              : () => unawaited(_deleteChannel()),
                          icon: const Icon(Icons.delete_outline),
                          label: Text(_deleting ? '删除中…' : '删除频道'),
                        ),
                      ],
                    ),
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
