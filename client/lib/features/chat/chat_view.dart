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
    try {
      final File file = await _files.download(token: token, attachment: attachment);
      if (mounted) ZFToast.show(context, '已保存：${file.path}');
    } on ApiFailure catch (e) {
      if (mounted) ZFToast.show(context, e.safeMessage, error: true);
    } on Object catch (_) {
      if (mounted) ZFToast.show(context, '下载失败，请重试', error: true);
    }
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
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: ZFSpacing.md, vertical: ZFSpacing.xs),
                child: Text('本机时间与服务器偏差较大，可能影响消息时间显示，请校准系统时间。',
                  style: TextStyle(color: ZFColors.away, fontSize: ZFText.caption)),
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
      padding: const EdgeInsets.fromLTRB(ZFSpacing.md, ZFSpacing.md, ZFSpacing.sm, ZFSpacing.xs),
      child: Row(
        children: <Widget>[
          const Text('聊天', style: TextStyle(fontSize: ZFText.title, fontWeight: FontWeight.w600)),
          const SizedBox(width: ZFSpacing.sm),
          Text('${_chat.members.length} 人',
              style: TextStyle(fontSize: ZFText.caption, color: p.textSecondary)),
          if (unread > 0) ...[
            const SizedBox(width: ZFSpacing.sm),
            ZFBadge(count: unread),
          ],
          const Spacer(),
          IconButton(
            tooltip: _membersTab ? '消息' : '成员',
            onPressed: () => setState(() => _membersTab = !_membersTab),
            icon: Icon(_membersTab ? Icons.chat_bubble_outline : Icons.group_outlined,
                size: 18, color: p.textSecondary),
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
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md, vertical: ZFSpacing.sm),
      itemCount: messages.length,
      itemBuilder: (BuildContext context, int index) {
        final ChatMessage m = messages[index];
        return ZFMessageBubble(
          senderName: m.senderName,
          body: m.text,
          timestamp: _formatTime(m.ts),
          own: m.isSelf,
          hasAttachment: m.hasAttachment,
          attachmentLabel: m.attachment?.name,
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
      padding: const EdgeInsets.symmetric(horizontal: ZFSpacing.md, vertical: ZFSpacing.sm),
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
      padding: const EdgeInsets.all(ZFSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_pendingAttachment != null)
            Padding(
              padding: const EdgeInsets.only(bottom: ZFSpacing.sm),
              child: Row(
                children: <Widget>[
                  const Icon(Icons.attachment, size: 14, color: ZFColors.muted),
                  const SizedBox(width: ZFSpacing.xs),
                  Expanded(
                    child: Text(_pendingAttachment!.name,
                        style: const TextStyle(fontSize: ZFText.caption)),
                  ),
                  IconButton(
                    tooltip: '移除附件',
                    onPressed: () => setState(() => _pendingAttachment = null),
                    icon: const Icon(Icons.close, size: 14),
                  ),
                ],
              ),
            ),
          Row(
            children: <Widget>[
              IconButton(
                tooltip: _uploading ? '上传中…' : '发送附件（≤ 8 MB）',
                onPressed: inRoom && !_uploading ? _pickAndUpload : null,
                icon: Icon(Icons.attach_file, size: 18, color: p.textSecondary),
              ),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: p.overlay,
                    borderRadius: BorderRadius.circular(ZFRadius.lg),
                    border: Border.all(color: p.border),
                  ),
                  child: TextField(
                    controller: _input,
                    enabled: inRoom,
                    maxLength: AppConfig.maxMessageChars,
                    minLines: 1,
                    maxLines: 3,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => canSend ? _send() : null,
                    onChanged: (_) => setState(() {}),
                    style: const TextStyle(fontSize: ZFText.bodySm),
                    decoration: InputDecoration(
                      hintText: inRoom ? '输入消息…' : '进入房间后可发送消息',
                      hintStyle: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm),
                      border: InputBorder.none,
                      counterText: '',
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: ZFSpacing.md, vertical: ZFSpacing.md),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: ZFSpacing.sm),
              ZFButton(
                label: '发送',
                onPressed: canSend ? _send : null,
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: ZFSpacing.xs),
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
