/// 频道页：加入频道、成员、聊天消息与附件上传/预览。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'package:zfvoice_client/core/byte_format.dart';
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/time_format.dart';
import 'package:zfvoice_client/features/chat/message_export.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/livekit_voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
import 'package:zfvoice_client/features/voice/voice_sound_player.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/attachment_controller.dart';
import 'package:zfvoice_client/state/channels_controller.dart';
import 'package:zfvoice_client/state/chat_controller.dart';
import 'package:zfvoice_client/state/chat_unread_tracker.dart';
import 'package:zfvoice_client/state/view_status.dart';
import 'package:zfvoice_client/state/voice_room_controller.dart';
import 'package:zfvoice_client/ui/widgets/async_section.dart';
import 'package:zfvoice_client/ui/widgets/user_profile_dialog.dart';
import 'package:zfvoice_client/ui/widgets/voice_room_panel.dart';

class ChannelPage extends StatefulWidget {
  const ChannelPage({
    super.key,
    required this.session,
    required this.serverId,
    required this.channel,
    this.voiceGateway,
    this.voiceSettingsStore,
    this.voiceSoundPlayer,
    this.exportDirectoryProvider,
  });

  final AppSessionController session;
  final String serverId;
  final Channel channel;

  /// 语音网关工厂；测试注入内存替身，生产使用 LiveKit 适配器。
  final VoiceRoomGateway Function()? voiceGateway;

  /// 语音设置存储；测试可注入内存实现，生产默认写入应用支持目录。
  final VoiceSettingsStore? voiceSettingsStore;

  /// 提示音播放器；测试注入静音实现，生产使用打包音效。
  final VoiceSoundPlayer? voiceSoundPlayer;

  /// 聊天记录导出目录；测试注入临时目录，生产写入系统文档目录。
  final Future<Directory> Function()? exportDirectoryProvider;

  @override
  State<ChannelPage> createState() => _ChannelPageState();
}

class _ChannelPageState extends State<ChannelPage> {
  late final ChatController _chat =
      ChatController(widget.session, channelId: widget.channel.channelId);
  late final ChannelsController _channels = ChannelsController(widget.session);
  late final AttachmentController _attachments =
      AttachmentController(widget.session);
  late final VoiceRoomController _voice = VoiceRoomController(
    session: widget.session,
    gateway: (widget.voiceGateway ?? LiveKitVoiceGateway.new)(),
    settingsStore: widget.voiceSettingsStore ?? FileVoiceSettingsStore(),
  );
  late final VoiceSoundPlayer _sounds =
      widget.voiceSoundPlayer ?? AssetVoiceSoundPlayer();
  late final VoicePresenceSoundTracker _presence =
      VoicePresenceSoundTracker(_sounds);

  final TextEditingController _messageInput = TextEditingController();
  final TextEditingController _searchInput = TextEditingController();
  bool _searchOpen = false;
  String _searchQuery = '';
  final TextEditingController _joinPassword = TextEditingController();
  final TextEditingController _filePath = TextEditingController();
  final TextEditingController _attachmentId = TextEditingController();
  final ScrollController _messagesScroll = ScrollController();
  final ChatUnreadTracker _unread = ChatUnreadTracker();
  StreamSubscription<void>? _chatUpdatesSubscription;
  Timer? _chatRefreshTimer;

  @override
  void initState() {
    super.initState();
    _voice.addListener(_onVoiceChanged);
    _chat.addListener(_onChatChanged);
    _messagesScroll.addListener(_onMessagesScroll);
    _chatUpdatesSubscription = _voice.chatUpdates.listen((_) {
      _chatRefreshTimer?.cancel();
      _chatRefreshTimer = Timer(
        const Duration(milliseconds: 250),
        () => unawaited(_chat.refreshLatest()),
      );
    });
    unawaited(_chat.load());
  }

  /// 消息按“最新在前”排列；在顶部时新消息自动回到最新，翻阅历史时只累计未读提示。
  void _onChatChanged() {
    final bool grew = _chat.messages.length > _unread.knownCount;
    final bool atTop =
        !_messagesScroll.hasClients || _messagesScroll.offset <= 24;
    final bool shouldScroll = _unread.onMessagesChanged(
      count: _chat.messages.length,
      atTop: atTop,
    );
    if (!grew) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      setState(() {});
      if (!shouldScroll || !_messagesScroll.hasClients) {
        return;
      }
      unawaited(
        _messagesScroll.animateTo(
          0,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  /// 回到底部（最新消息）即视为已读。
  void _onMessagesScroll() {
    if (_unread.unread == 0) {
      return;
    }
    if (!_messagesScroll.hasClients || _messagesScroll.offset <= 24) {
      _unread.markRead();
      if (mounted) {
        setState(() {});
      }
    }
  }

  void _jumpToLatest() {
    _unread.markRead();
    setState(() {});
    if (_messagesScroll.hasClients) {
      unawaited(
        _messagesScroll.animateTo(
          0,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        ),
      );
    }
  }

  @override
  void dispose() {
    _chatRefreshTimer?.cancel();
    _chat.removeListener(_onChatChanged);
    _messagesScroll.removeListener(_onMessagesScroll);
    _messagesScroll.dispose();
    unawaited(_chatUpdatesSubscription?.cancel());
    _voice.removeListener(_onVoiceChanged);
    _chat.dispose();
    _channels.dispose();
    _attachments.dispose();
    _voice.dispose();
    unawaited(_sounds.dispose());
    _messageInput.dispose();
    _searchInput.dispose();
    _joinPassword.dispose();
    _filePath.dispose();
    _attachmentId.dispose();
    super.dispose();
  }

  /// 只在已连接阶段比较远端成员集合；首次快照与重连恢复不播放提示音。
  void _onVoiceChanged() {
    _presence.update(
      inRoom: _voice.phase.isInRoom,
      reconnecting: _voice.phase == VoiceConnectionPhase.reconnecting,
      remoteIdentities: <String>[
        for (final VoiceParticipant participant in _voice.participants)
          if (!participant.isLocal) participant.identity,
      ],
      soundsEnabled: _voice.soundsEnabled,
    );
  }

  Future<void> _join() async {
    final ChannelJoinResult? joined = await _channels.join(
      channelId: widget.channel.channelId,
      password: _joinPassword.text,
    );
    if (!mounted) {
      return;
    }
    if (joined == null) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '已加入房间 ${joined.roomName}'
          '（发布：${joined.canPublish ? "允许" : "禁止"}，'
          '订阅：${joined.canSubscribe ? "允许" : "禁止"}）',
        ),
      ),
    );
  }

  Future<void> _showMembers() async {
    await _channels.loadMembers(widget.channel.channelId);
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('频道成员'),
        content: SizedBox(
          width: 360,
          height: 320,
          child: ListenableBuilder(
            listenable: _channels,
            builder: (BuildContext context, _) {
              if (_channels.members.isEmpty) {
                return const Center(child: Text('暂无可见成员'));
              }
              return ListView(
                children: <Widget>[
                  for (final Member member in _channels.members)
                    ListTile(
                      onTap: () => unawaited(
                        UserProfileDialog.show(
                          dialogContext,
                          session: widget.session,
                          userId: member.userId,
                        ),
                      ),
                      title: Text(member.nickname ?? member.userId),
                      subtitle: Text('角色：${member.role.wireValue}'),
                    ),
                ],
              );
            },
          ),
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

  Future<void> _upload() async {
    final String? attachmentId = await _attachments.upload(
      channelId: widget.channel.channelId,
      filePath: _filePath.text.trim(),
    );
    if (!mounted || attachmentId == null) {
      return;
    }
    _chat.attachPendingAttachment(attachmentId);
    _attachmentId.text = attachmentId;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('附件已上传：$attachmentId（已绑定到下一条消息）')),
    );
  }

  Future<void> _preview() async {
    final bool ok = await _attachments.preview(_attachmentId.text.trim());
    if (!mounted || !ok) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '已读取前 ${_attachments.previewLength} 字节'
          '（${_attachments.previewContentType ?? "未知类型"}，'
          '${_attachments.previewPartial ? "206 部分内容" : "200 完整响应"}）',
        ),
      ),
    );
  }

  Future<void> _download() async {
    final String? path = await _attachments.download(_attachmentId.text.trim());
    if (!mounted || path == null) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('附件已下载到：$path')),
    );
  }

  Future<void> _delete() async {
    final String attachmentId = _attachmentId.text.trim();
    final bool ok = await _attachments.delete(attachmentId);
    if (!mounted || !ok) {
      return;
    }
    if (_chat.pendingAttachmentId == attachmentId) {
      _chat.attachPendingAttachment(null);
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('附件已删除：$attachmentId')),
    );
  }

  Future<void> _send() async {
    final String content = _messageInput.text;
    if (content.trim().isEmpty) {
      return;
    }
    final ChatMessage? sent = await _chat.send(content);
    if (sent != null) {
      _messageInput.clear();
      _jumpToLatest();
      unawaited(_voice.announceChatUpdate(sent.messageId));
    }
  }

  /// 重发上一条失败消息，复用同一幂等键，成功后清空输入框。
  Future<void> _retrySend() async {
    final String? content = _chat.pendingContent;
    if (content == null) {
      return;
    }
    final ChatMessage? sent = await _chat.send(content);
    if (sent != null) {
      _messageInput.clear();
      _jumpToLatest();
      unawaited(_voice.announceChatUpdate(sent.messageId));
    }
  }

  /// 长按消息：复制正文或删除。
  Future<void> _showMessageMenu(ChatMessage message) async {
    final String? action = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              key: const Key('message-copy'),
              leading: const Icon(Icons.copy_all_outlined),
              title: const Text('复制消息'),
              onTap: () => Navigator.of(sheetContext).pop('copy'),
            ),
            ListTile(
              key: const Key('message-menu-delete'),
              leading: const Icon(Icons.delete_outline),
              title: const Text('删除消息'),
              onTap: () => Navigator.of(sheetContext).pop('delete'),
            ),
            ListTile(
              key: const Key('message-menu-cancel'),
              leading: const Icon(Icons.close),
              title: const Text('取消'),
              onTap: () => Navigator.of(sheetContext).pop(),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) {
      return;
    }
    if (action == 'copy') {
      await Clipboard.setData(ClipboardData(text: message.content));
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('消息已复制')),
      );
      return;
    }
    if (action == 'delete' && !_chat.actionBusy) {
      await _chat.delete(message.messageId);
    }
  }

  Future<Directory> _defaultExportDirectory() async {
    final Directory base = await getApplicationDocumentsDirectory();
    return Directory(
      '${base.path}${Platform.pathSeparator}ZFVoice'
      '${Platform.pathSeparator}exports',
    );
  }

  /// 导出当前已加载的聊天记录；仅提示路径，不自动打开文件夹。
  Future<void> _exportMessages(MessageExportFormat format) async {
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    final List<ChatMessage> messages = _chat.messages;
    if (messages.isEmpty) {
      messenger.showSnackBar(const SnackBar(content: Text('暂无消息可导出')));
      return;
    }
    try {
      final Directory directory =
          await (widget.exportDirectoryProvider ?? _defaultExportDirectory)();
      final File file = await writeMessageExport(
        directory: directory,
        format: format,
        channelName: widget.channel.name,
        messages: messages,
      );
      if (!mounted) {
        return;
      }
      messenger.showSnackBar(
        SnackBar(content: Text('已导出 ${messages.length} 条消息到 ${file.path}')),
      );
    } catch (error) {
      if (!mounted) {
        return;
      }
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            '导出失败：${error is AppError ? describeError(error) : error}',
          ),
        ),
      );
    }
  }

  /// 搜索只覆盖当前已加载的消息，更早内容需先加载更多。
  List<ChatMessage> get _visibleMessages {
    final String query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) {
      return _chat.messages;
    }
    return <ChatMessage>[
      for (final ChatMessage message in _chat.messages)
        if (message.content.toLowerCase().contains(query) ||
            (message.senderDisplayName ?? '').toLowerCase().contains(query))
          message,
    ];
  }

  void _toggleSearch() {
    setState(() {
      _searchOpen = !_searchOpen;
      if (!_searchOpen) {
        _searchInput.clear();
        _searchQuery = '';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final Channel channel = widget.channel;
    final List<ChatMessage> visibleMessages = _visibleMessages;
    return Scaffold(
      appBar: AppBar(
        title: Text(channel.name),
        actions: <Widget>[
          IconButton(
            key: const Key('chat-search-toggle'),
            tooltip: _searchOpen ? '关闭搜索' : '搜索消息',
            onPressed: _toggleSearch,
            icon: Icon(_searchOpen ? Icons.search_off : Icons.search),
          ),
          PopupMenuButton<MessageExportFormat>(
            key: const Key('chat-export-menu'),
            tooltip: '导出聊天记录',
            icon: const Icon(Icons.ios_share_outlined),
            onSelected: (MessageExportFormat format) =>
                unawaited(_exportMessages(format)),
            itemBuilder: (BuildContext context) =>
                <PopupMenuEntry<MessageExportFormat>>[
              const PopupMenuItem<MessageExportFormat>(
                key: Key('chat-export-markdown'),
                value: MessageExportFormat.markdown,
                child: Text('导出 Markdown'),
              ),
              const PopupMenuItem<MessageExportFormat>(
                key: Key('chat-export-json'),
                value: MessageExportFormat.json,
                child: Text('导出 JSON'),
              ),
            ],
          ),
          IconButton(
            key: const Key('channel-members-button'),
            tooltip: '成员',
            onPressed: () => unawaited(_showMembers()),
            icon: const Icon(Icons.group_outlined),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge(
            <Listenable>[_chat, _channels, _attachments, _voice]),
        builder: (BuildContext context, _) {
          return Column(
            children: <Widget>[
              if (_searchOpen)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          key: const Key('chat-search-field'),
                          controller: _searchInput,
                          autofocus: true,
                          decoration: const InputDecoration(
                            hintText: '搜索已加载消息（内容或发送者）',
                            prefixIcon: Icon(Icons.search),
                            isDense: true,
                          ),
                          onChanged: (String value) =>
                              setState(() => _searchQuery = value),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${visibleMessages.length} 条',
                        key: const Key('chat-search-count'),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              if (channel.passwordRequired)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          key: const Key('join-password'),
                          controller: _joinPassword,
                          obscureText: true,
                          decoration: const InputDecoration(
                            labelText: '频道密码',
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton(
                        key: const Key('join-channel-button'),
                        onPressed: _channels.actionBusy
                            ? null
                            : () => unawaited(_join()),
                        child: const Text('加入频道'),
                      ),
                    ],
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FilledButton.tonal(
                      key: const Key('join-channel-button'),
                      onPressed: _channels.actionBusy
                          ? null
                          : () => unawaited(_join()),
                      child: const Text('加入频道'),
                    ),
                  ),
                ),
              if (_channels.errorText != null)
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Text(
                    _channels.errorText!,
                    key: const Key('join-error'),
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              const Divider(height: 16),
              VoiceRoomPanel(
                voice: _voice,
                onJoin: () => unawaited(_voice.join(
                  channelId: widget.channel.channelId,
                  password: _joinPassword.text,
                )),
              ),
              Expanded(
                child: Stack(
                  children: <Widget>[
                    Positioned.fill(
                      child: AsyncSection(
                        status: _chat.status,
                        errorText: _chat.errorText,
                        onRetry: () => unawaited(_chat.load()),
                        emptyText: '暂无消息',
                        child: _searchQuery.trim().isNotEmpty &&
                                visibleMessages.isEmpty
                            ? Center(
                                child: Text(
                                  '没有匹配的消息',
                                  key: const Key('chat-search-empty'),
                                ),
                              )
                            : ListView.builder(
                                key: const Key('messages-list'),
                                controller: _messagesScroll,
                                itemCount: visibleMessages.length + 1,
                                itemBuilder: (BuildContext context, int index) {
                                  if (index == visibleMessages.length) {
                                    if (!_chat.hasMore) {
                                      return const SizedBox(height: 16);
                                    }
                                    return Padding(
                                      padding: const EdgeInsets.all(12),
                                      child: OutlinedButton(
                                        key: const Key('messages-load-more'),
                                        onPressed: _chat.loadingMore
                                            ? null
                                            : () => unawaited(_chat.loadMore()),
                                        child: Text(
                                          _chat.loadingMore ? '加载中…' : '加载更早消息',
                                        ),
                                      ),
                                    );
                                  }
                                  final ChatMessage message =
                                      visibleMessages[index];
                                  return ListTile(
                                    key: Key('message-${message.messageId}'),
                                    onTap: message.senderId ==
                                            widget.session.session?.user.userId
                                        ? null
                                        : () => unawaited(
                                              UserProfileDialog.show(
                                                context,
                                                session: widget.session,
                                                userId: message.senderId,
                                              ),
                                            ),
                                    onLongPress: () =>
                                        unawaited(_showMessageMenu(message)),
                                    title: Row(
                                      children: <Widget>[
                                        Flexible(
                                          child: Text(
                                            message.senderDisplayName ??
                                                message.senderId,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Text(
                                          formatClock(message.createdAt),
                                          key: Key(
                                              'message-time-${message.messageId}'),
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodySmall,
                                        ),
                                      ],
                                    ),
                                    subtitle: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: <Widget>[
                                        Text(message.content),
                                        if (message.editedAt != null)
                                          Text(
                                            '已编辑',
                                            key: Key(
                                                'message-edited-${message.messageId}'),
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodySmall,
                                          ),
                                        if (message.attachmentIds.isNotEmpty)
                                          Text(
                                            '附件：${message.attachmentIds.join(", ")}',
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodySmall,
                                          ),
                                      ],
                                    ),
                                    trailing: IconButton(
                                      key: Key('delete-${message.messageId}'),
                                      tooltip: '删除消息',
                                      onPressed: _chat.actionBusy
                                          ? null
                                          : () => unawaited(
                                              _chat.delete(message.messageId)),
                                      icon: const Icon(Icons.delete_outline),
                                    ),
                                  );
                                },
                              ),
                      ),
                    ),
                    if (_unread.unread > 0)
                      Positioned(
                        top: 8,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: FilledButton.tonalIcon(
                            key: const Key('chat-unread-button'),
                            onPressed: _jumpToLatest,
                            icon: const Icon(Icons.arrow_upward, size: 18),
                            label: Text('${_unread.unread} 条新消息'),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (_chat.errorText != null && _chat.status == ViewStatus.ready)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          _chat.errorText!,
                          key: const Key('chat-action-error'),
                          style: TextStyle(
                              color: Theme.of(context).colorScheme.error),
                        ),
                      ),
                      if (_chat.pendingContent != null)
                        TextButton(
                          key: const Key('retry-send-button'),
                          onPressed: _chat.actionBusy
                              ? null
                              : () => unawaited(_retrySend()),
                          child: const Text('重试发送'),
                        ),
                    ],
                  ),
                ),
              _AttachmentBar(
                attachments: _attachments,
                filePath: _filePath,
                attachmentId: _attachmentId,
                onUpload: () => unawaited(_upload()),
                onPreview: () => unawaited(_preview()),
                onDownload: () => unawaited(_download()),
                onDelete: () => unawaited(_delete()),
                onCancelDownload: _attachments.cancelDownload,
              ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          key: const Key('message-input'),
                          controller: _messageInput,
                          maxLength: Contract.maxMessageLength,
                          textInputAction: TextInputAction.send,
                          decoration: InputDecoration(
                            labelText: '消息（≤${Contract.maxMessageLength} 字符）',
                            helperText: _chat.pendingAttachmentId == null
                                ? '最多附带 1 个附件'
                                : '已绑定附件：${_chat.pendingAttachmentId}',
                          ),
                          onSubmitted: (_) => unawaited(_send()),
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton(
                        key: const Key('send-message-button'),
                        onPressed:
                            _chat.actionBusy ? null : () => unawaited(_send()),
                        child: const Text('发送'),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _AttachmentBar extends StatelessWidget {
  const _AttachmentBar({
    required this.attachments,
    required this.filePath,
    required this.attachmentId,
    required this.onUpload,
    required this.onPreview,
    required this.onDownload,
    required this.onDelete,
    required this.onCancelDownload,
  });

  final AttachmentController attachments;
  final TextEditingController filePath;
  final TextEditingController attachmentId;
  final VoidCallback onUpload;
  final VoidCallback onPreview;
  final VoidCallback onDownload;
  final VoidCallback onDelete;
  final VoidCallback onCancelDownload;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('attachment-path'),
                  controller: filePath,
                  decoration: const InputDecoration(
                    labelText: '本机文件路径（流式上传，不整文件入内存）',
                  ),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.tonal(
                key: const Key('upload-attachment-button'),
                onPressed: attachments.actionBusy ? null : onUpload,
                child: const Text('上传附件'),
              ),
            ],
          ),
          if (attachments.actionBusy && !attachments.downloading) ...<Widget>[
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: attachments.totalBytes == 0 ? null : attachments.progress,
            ),
            const SizedBox(height: 4),
            Text(
              '已上传 ${attachments.uploadedBytes} / ${attachments.totalBytes} 字节'
              '（当前不支持中途取消）',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (attachments.downloading) ...<Widget>[
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: attachments.downloadTotalBytes == 0
                  ? null
                  : attachments.downloadProgress,
            ),
            const SizedBox(height: 4),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '已下载 ${formatBytes(attachments.downloadedBytes)} / '
                    '${formatBytes(attachments.downloadTotalBytes)}'
                    '${attachments.downloadBytesPerSecond == null ? '' : ' · ${formatRate(attachments.downloadBytesPerSecond!)}'}'
                    '${attachments.downloadEta == null ? '' : ' · ${formatEta(attachments.downloadEta!)}'}',
                    key: const Key('attachment-download-progress'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  key: const Key('cancel-download-button'),
                  onPressed: attachments.downloadCancelRequested
                      ? null
                      : onCancelDownload,
                  child: Text(
                      attachments.downloadCancelRequested ? '取消中…' : '取消下载'),
                ),
              ],
            ),
          ],
          if (!attachments.downloading && attachments.lastDownloadCancelled)
            Text(
              '下载已取消，已下载部分已保留，下次下载同一附件将从断点续传。',
              key: const Key('attachment-download-cancelled'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (attachments.errorText != null)
            Text(
              attachments.errorText!,
              key: const Key('attachment-error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('attachment-id'),
                  controller: attachmentId,
                  decoration: const InputDecoration(
                    labelText: '附件 ID（预览 / 下载 / 删除）',
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                key: const Key('preview-attachment-button'),
                onPressed: attachments.actionBusy ? null : onPreview,
                child: const Text('预览下载'),
              ),
              const SizedBox(width: 8),
              IconButton(
                key: const Key('download-attachment-button'),
                tooltip: '下载到本地',
                onPressed: attachments.actionBusy ? null : onDownload,
                icon: const Icon(Icons.download),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                key: const Key('delete-attachment-button'),
                onPressed: attachments.actionBusy ? null : onDelete,
                child: const Text('删除附件'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
