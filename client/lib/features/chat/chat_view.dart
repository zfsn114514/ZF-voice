/// 房间聊天面板（FR-08 / AC-15~17 / FR-13 / AC-24）：
///
/// - 消息流（昵称 / 头像 / 服务端时间）、本地 200 条落盘、未读累计；
/// - 附件 8 MiB 本地拦截、上传/下载带进度与取消、Range 续传；
/// - 成员列表（在线状态 + 角色），管理员踢人 / 禁言，无权限菜单禁用并说明原因。
library;

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/config.dart';
import '../../core/errors.dart';
import '../../core/runtime_config.dart';
import '../../design/components/avatar.dart';
import '../../design/components/basic.dart';
import '../../design/components/message_bubble.dart';
import '../../design/components/panel.dart';
import '../../design/components/tiles.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../auth/auth_controller.dart';
import '../room/room_controller.dart';
import 'attachment_policy.dart';
import 'chat_controller.dart';
import 'chat_models.dart';
import 'site_files_api.dart';

class ChatView extends StatefulWidget {
  const ChatView({
    super.key,
    required this.room,
    required this.auth,
  });

  final RoomController room;
  final AuthController auth;

  @override
  State<ChatView> createState() => _ChatViewState();
}

class _ChatViewState extends State<ChatView> {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  late final SiteFilesApi _files = SiteFilesApi(siteBaseUrl: RuntimeConfig.siteBaseUrl);

  bool _membersTab = false;
  bool _uploading = false;
  ChatAttachment? _pendingAttachment;
  final Set<String> _downloading = <String>{};

  ChatController get _chat => widget.room.chat;

  @override
  void initState() {
    super.initState();
    _chat.markActiveChannel(widget.room.activeChannelId);
  }

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    _files.close();
    super.dispose();
  }

  String _formatTime(int ts) {
    if (ts <= 0) return '';
    final DateTime dt = DateTime.fromMillisecondsSinceEpoch(ts).toLocal();
    final String hh = dt.hour.toString().padLeft(2, '0');
    final String mm = dt.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 150),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _pickAndUpload() async {
    final String? token = widget.auth.token;
    if (token == null) {
      ZFToast.show(context, '登录后才能发送附件', error: true);
      return;
    }
    final String? channelId = widget.room.activeChannelId;
    if (channelId == null) return;
    try {
      final XFile? file = await openFile();
      if (file == null) return;
      final int length = await File(file.path).length();
      final String? reject = AttachmentPolicy.rejectionReason(length);
      if (reject != null) {
        if (mounted) ZFToast.show(context, reject, error: true);
        return;
      }
      setState(() => _uploading = true);
      final ChatAttachment attachment = await _files.upload(
        token: token,
        channelId: channelId,
        file: File(file.path),
      );
      setState(() => _pendingAttachment = attachment);
      if (mounted) ZFToast.show(context, '附件已就绪，点发送一起发出');
    } on ApiFailure catch (e) {
      if (mounted) ZFToast.show(context, e.safeMessage, error: true);
    } on Object catch (_) {
      if (mounted) ZFToast.show(context, '附件上传失败，请重试', error: true);
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _send() async {
    final String text = _input.text;
    final String? reason = _chat.validationReason(text);
    if (reason != null) {
      ZFToast.show(context, reason, error: true);
      return;
    }
    final String? sendError = _chat.sendText(
      text,
      attachment: _pendingAttachment,
    );
    if (sendError != null) {
      ZFToast.show(context, sendError, error: true);
      return;
    }
    _input.clear();
    setState(() => _pendingAttachment = null);
    _scrollToBottom();
  }

  Future<void> _downloadAttachment(ChatAttachment attachment) async {
    final String? token = widget.auth.token;
    if (token == null) {
      ZFToast.show(context, '登录后才能下载附件', error: true);
      return;
    }
    if (_downloading.contains(attachment.id)) return;
    setState(() => _downloading.add(attachment.id));
    try {
      final File file = await _files.download(token: token, attachment: attachment);
      if (mounted) ZFToast.show(context, '已保存：${file.path}');
    } on ApiFailure catch (e) {
      if (mounted) ZFToast.show(context, e.safeMessage, error: true);
    } on Object catch (_) {
      if (mounted) ZFToast.show(context, '下载失败，请重试', error: true);
    } finally {
      if (mounted) setState(() => _downloading.remove(attachment.id));
    }
  }

  bool _groupedWith(ChatMessage previous, ChatMessage current) {
    if (previous.senderId != current.senderId) return false;
    if (previous.isSelf != current.isSelf) return false;
    if (previous.ts > 0 && current.ts > 0 && (current.ts - previous.ts) > 5 * 60 * 1000) {
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return ListenableBuilder(
      listenable: _chat,
      builder: (BuildContext context, _) {
        final bool inRoom = widget.room.isInRoom;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _header(p, inRoom),
            if (_chat.clockSkewWarning)
              Padding(
                padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, 0, ZFSpacing.lg, ZFSpacing.xs),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: ZFSpacing.md,
                    vertical: ZFSpacing.xs + 2,
                  ),
                  decoration: BoxDecoration(
                    color: ZFColors.away.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(ZFRadius.sm),
                    border: Border.all(color: ZFColors.away.withValues(alpha: 0.35)),
                  ),
                  child: const Text(
                    '本机时间与服务器偏差较大，可能影响消息时间显示，请校准系统时间。',
                    style: TextStyle(color: ZFColors.away, fontSize: ZFText.caption),
                  ),
                ),
              ),
            Expanded(
              child: _membersTab ? _memberList(p) : _messageList(p, inRoom),
            ),
            _inputBar(p, inRoom),
          ],
        );
      },
    );
  }

  Widget _header(ZFPalette p, bool inRoom) {
    final int unread = _chat.totalUnread;
    return Padding(
      padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, ZFSpacing.md, ZFSpacing.lg, ZFSpacing.sm),
      child: Row(
        children: <Widget>[
          const Text(
            '聊天',
            style: TextStyle(fontSize: ZFText.title, fontWeight: FontWeight.w700),
          ),
          const SizedBox(width: ZFSpacing.sm),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.sm + 2, vertical: 3),
            decoration: BoxDecoration(
              color: p.overlay,
              borderRadius: BorderRadius.circular(ZFRadius.full),
            ),
            child: Text(
              '${_chat.members.length} 人',
              style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary),
            ),
          ),
          if (unread > 0) ...<Widget>[
            const SizedBox(width: ZFSpacing.sm),
            ZFBadge(count: unread),
          ],
          const Spacer(),
          Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: p.overlay,
              borderRadius: BorderRadius.circular(ZFRadius.full),
              border: Border.all(color: p.border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                _HeaderTab(
                  label: '消息',
                  icon: Icons.chat_bubble_outline,
                  selected: !_membersTab,
                  onTap: () => setState(() => _membersTab = false),
                ),
                _HeaderTab(
                  label: '成员',
                  icon: Icons.group_outlined,
                  selected: _membersTab,
                  onTap: () => setState(() => _membersTab = true),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _messageList(ZFPalette p, bool inRoom) {
    final List<ChatMessage> messages = _chat.messages;
    if (messages.isEmpty) {
      return ZFEmptyState(
        icon: Icons.chat_bubble_outline,
        title: inRoom ? '还没有消息' : '进入房间后可聊天',
        subtitle: '消息仅保留在本机，重启后可见最近 200 条',
      );
    }
    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, ZFSpacing.xs, ZFSpacing.lg, ZFSpacing.sm),
      itemCount: messages.length,
      itemBuilder: (BuildContext context, int index) {
        final ChatMessage m = messages[index];
        final bool samePrev = index > 0 && _groupedWith(messages[index - 1], m);
        final bool sameNext =
            index < messages.length - 1 && _groupedWith(m, messages[index + 1]);
        return ZFMessageBubble(
          senderName: m.senderName,
          body: m.text,
          timestamp: _formatTime(m.ts),
          own: m.isSelf,
          hasAttachment: m.hasAttachment,
          attachmentLabel: m.attachment?.name,
          attachmentSize: m.attachment?.size,
          attachmentBusy: _downloading.contains(m.id),
          sameAsPrevious: samePrev,
          sameAsNext: sameNext,
          onAttachmentTap: m.hasAttachment ? () => _downloadAttachment(m.attachment!) : null,
        );
      },
    );
  }

  Widget _memberList(ZFPalette p) {
    final List<RoomMember> members = _chat.members;
    if (members.isEmpty) {
      return const ZFEmptyState(icon: Icons.group_outlined, title: '暂无成员');
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, ZFSpacing.xs, ZFSpacing.lg, ZFSpacing.sm),
      itemCount: members.length,
      itemBuilder: (BuildContext context, int index) {
        final RoomMember m = members[index];
        return ZFMemberTile(
          name: m.name,
          roleLabel: m.roleLabel,
          muted: !m.mic,
          presence: m.speaking ? ZFPresence.online : ZFPresence.away,
          trailing: _memberMenu(p, m),
        );
      },
    );
  }

  Widget? _memberMenu(ZFPalette p, RoomMember member) {
    final bool canAdmin = _chat.canAdmin;
    return PopupMenuButton<String>(
      enabled: canAdmin,
      tooltip: canAdmin ? '管理成员' : '仅管理员可踢出 / 禁言成员',
      padding: EdgeInsets.zero,
      color: p.card,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(ZFRadius.md),
        side: BorderSide(color: p.border),
      ),
      icon: Icon(Icons.more_horiz, size: 16, color: p.textSecondary),
      onSelected: (String value) {
        if (value == 'kick') _chat.kickMember(member.id);
        if (value == 'mute') _chat.muteMember(member.id);
      },
      itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
        const PopupMenuItem<String>(value: 'kick', child: Text('踢出房间')),
        PopupMenuItem<String>(value: 'mute', child: Text(member.mic ? '禁言' : '解除禁言')),
      ],
    );
  }

  Widget _inputBar(ZFPalette p, bool inRoom) {
    final String? reason = _chat.validationReason(_input.text);
    final bool canSend = inRoom && reason == null && !_uploading;
    return Padding(
      padding: const EdgeInsets.fromLTRB(ZFSpacing.lg, ZFSpacing.xs, ZFSpacing.lg, ZFSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.all(ZFSpacing.sm),
            decoration: BoxDecoration(
              color: p.card,
              borderRadius: BorderRadius.circular(ZFRadius.lg),
              border: Border.all(color: p.border),
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: Colors.black.withValues(alpha: p.brightness == Brightness.dark ? 0.24 : 0.08),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (_pendingAttachment != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: ZFSpacing.sm),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: ZFSpacing.sm,
                        vertical: ZFSpacing.xs + 2,
                      ),
                      decoration: BoxDecoration(
                        color: p.overlay,
                        borderRadius: BorderRadius.circular(ZFRadius.md),
                        border: Border.all(color: p.border),
                      ),
                      child: Row(
                        children: <Widget>[
                          const Icon(Icons.attachment, size: 15, color: ZFColors.muted),
                          const SizedBox(width: ZFSpacing.xs),
                          Expanded(
                            child: Text(
                              _pendingAttachment!.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: ZFText.caption, color: p.textPrimary),
                            ),
                          ),
                          Tooltip(
                            message: '移除附件',
                            child: InkWell(
                              borderRadius: BorderRadius.circular(ZFRadius.full),
                              onTap: () => setState(() => _pendingAttachment = null),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: ZFSpacing.sm,
                                  vertical: 3,
                                ),
                                child: Text(
                                  '取消',
                                  style: TextStyle(
                                    fontSize: ZFText.caption,
                                    color: p.textSecondary,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: <Widget>[
                    _RoundAction(
                      icon: _uploading ? null : Icons.attach_file,
                      busy: _uploading,
                      tooltip: _uploading ? '上传中…' : '发送附件（≤ 8 MB）',
                      onTap: inRoom && !_uploading ? _pickAndUpload : null,
                    ),
                    const SizedBox(width: ZFSpacing.sm),
                    Expanded(
                      child: TextField(
                        controller: _input,
                        enabled: inRoom,
                        maxLength: AppConfig.maxMessageChars,
                        minLines: 1,
                        maxLines: 3,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => canSend ? _send() : null,
                        onChanged: (_) => setState(() {}),
                        style: TextStyle(fontSize: ZFText.bodySm, color: p.textPrimary),
                        decoration: InputDecoration(
                          hintText: inRoom ? '输入消息…' : '进入房间后可发送消息',
                          hintStyle: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm),
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          disabledBorder: InputBorder.none,
                          errorBorder: InputBorder.none,
                          focusedErrorBorder: InputBorder.none,
                          isCollapsed: true,
                          counterText: '',
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: ZFSpacing.sm,
                            vertical: ZFSpacing.sm + 2,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: ZFSpacing.sm),
                    _SendButton(enabled: canSend, onTap: canSend ? _send : null),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: ZFSpacing.xs, right: ZFSpacing.xs),
            child: Text(
              '${_input.text.runes.length}/${AppConfig.maxMessageChars}',
              style: TextStyle(fontSize: 10, color: p.textSecondary),
              textAlign: TextAlign.end,
            ),
          ),
        ],
      ),
    );
  }
}

/// 页头消息 / 成员胶囊切换项。
class _HeaderTab extends StatelessWidget {
  const _HeaderTab({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final BorderRadius radius = BorderRadius.circular(ZFRadius.full);
    return Material(
      color: selected ? accent.withValues(alpha: 0.16) : Colors.transparent,
      borderRadius: radius,
      child: InkWell(
        borderRadius: radius,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 14, color: selected ? accent : p.textSecondary),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: ZFText.caption,
                  color: selected ? p.textPrimary : p.textSecondary,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 输入条左侧圆形操作按钮（附件）。
class _RoundAction extends StatelessWidget {
  const _RoundAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.busy = false,
  });

  final IconData? icon;
  final String tooltip;
  final VoidCallback? onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final bool enabled = onTap != null;
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: enabled ? 1 : 0.45,
        child: Material(
          color: p.overlay,
          shape: CircleBorder(side: BorderSide(color: p.border)),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: SizedBox(
              width: 38,
              height: 38,
              child: busy
                  ? Padding(
                      padding: const EdgeInsets.all(11),
                      child: CircularProgressIndicator(strokeWidth: 2, color: p.textSecondary),
                    )
                  : Icon(icon ?? Icons.attach_file, size: 18, color: p.textSecondary),
            ),
          ),
        ),
      ),
    );
  }
}

/// 圆形发送按钮（可发送主色 / 禁用态）。
class _SendButton extends StatelessWidget {
  const _SendButton({required this.enabled, required this.onTap});

  final bool enabled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    final Color onAccent =
        accent.computeLuminance() > 0.5 ? const Color(0xFF101216) : Colors.white;
    final Color bg = enabled ? accent : p.overlay;
    final Color fg = enabled ? onAccent : p.textSecondary;
    return Tooltip(
      message: '发送',
      child: AnimatedContainer(
        duration: ZFMotion.standard,
        curve: ZFMotion.standardCurve,
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: bg,
          shape: BoxShape.circle,
          border: Border.all(color: enabled ? accent : p.border),
        ),
        child: Material(
          color: Colors.transparent,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: Icon(Icons.send_rounded, size: 17, color: fg),
          ),
        ),
      ),
    );
  }
}
