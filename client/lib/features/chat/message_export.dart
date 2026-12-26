/// 聊天记录导出：Markdown 便于阅读，JSON 便于备份与后续恢复。
///
/// 服务端仅保留最近 90 天消息，导出内容只是当前已加载的一页/多页历史，
/// 因此文件头会写明消息数与保留策略，避免被误当作永久归档。
library;

import 'dart:convert';
import 'dart:io';

import 'package:zfvoice_client/core/time_format.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';

/// 导出格式。
enum MessageExportFormat {
  markdown('md', 'Markdown'),
  json('json', 'JSON');

  const MessageExportFormat(this.extension, this.label);

  final String extension;
  final String label;
}

/// 消息按“最新在前”传入，导出时统一翻转为时间正序。
List<ChatMessage> chronologicalMessages(List<ChatMessage> messages) {
  final List<ChatMessage> ordered = List<ChatMessage>.of(messages);
  ordered.sort((ChatMessage a, ChatMessage b) {
    final int byTime = a.createdAt.compareTo(b.createdAt);
    return byTime != 0 ? byTime : a.messageId.compareTo(b.messageId);
  });
  return ordered;
}

String _senderOf(ChatMessage message) {
  final String? name = message.senderDisplayName;
  if (message.deletedAt != null) {
    return '${name ?? message.senderId}（已删除）';
  }
  return name ?? message.senderId;
}

String _attachmentNote(ChatMessage message) {
  if (message.attachmentIds.isEmpty) {
    return '';
  }
  return '\n\n> 附件：${message.attachmentIds.join('、')}';
}

/// 生成 Markdown 文本记录。
String buildMarkdownExport({
  required String channelName,
  String? serverName,
  required List<ChatMessage> messages,
  required DateTime exportedAt,
}) {
  final List<ChatMessage> ordered = chronologicalMessages(messages);
  final StringBuffer buffer = StringBuffer()
    ..writeln('# $channelName 聊天记录')
    ..writeln()
    ..writeln('- 导出时间：${formatDateTime(exportedAt)}')
    ..writeln('- 消息数：${ordered.length}')
    ..writeln('- 服务端保留：最近 90 天（更早的消息已被清理）');
  if (serverName != null && serverName.trim().isNotEmpty) {
    buffer.writeln('- 服务器：$serverName');
  }
  buffer
    ..writeln()
    ..writeln('---')
    ..writeln();
  for (final ChatMessage message in ordered) {
    buffer
      ..writeln('**${_senderOf(message)}** · '
          '${formatDateTime(message.createdAt)}')
      ..writeln();
    if (message.deletedAt != null) {
      buffer.writeln('_（消息已删除）_');
    } else {
      buffer.writeln(message.content);
      if (message.editedAt != null) {
        buffer.writeln();
        buffer.writeln('_（已编辑）_');
      }
      final String note = _attachmentNote(message);
      if (note.isNotEmpty) {
        buffer.writeln(note);
      }
    }
    buffer
      ..writeln()
      ..writeln('---')
      ..writeln();
  }
  return buffer.toString();
}

/// 生成 JSON 文本记录。
String buildJsonExport({
  required String channelName,
  String? serverName,
  required List<ChatMessage> messages,
  required DateTime exportedAt,
}) {
  final List<ChatMessage> ordered = chronologicalMessages(messages);
  final Map<String, Object?> payload = <String, Object?>{
    'exportedAt': exportedAt.toUtc().toIso8601String(),
    'serverName': serverName,
    'channelName': channelName,
    'messageCount': ordered.length,
    'retentionDays': 90,
    'messages': <Object?>[
      for (final ChatMessage message in ordered)
        <String, Object?>{
          'messageId': message.messageId,
          'channelId': message.channelId,
          'serverId': message.serverId,
          'senderId': message.senderId,
          'senderDisplayName': message.senderDisplayName,
          'content': message.content,
          'attachmentIds': message.attachmentIds,
          'createdAt': message.createdAt.toUtc().toIso8601String(),
          'editedAt': message.editedAt?.toUtc().toIso8601String(),
          'deletedAt': message.deletedAt?.toUtc().toIso8601String(),
        },
    ],
  };
  return const JsonEncoder.withIndent('  ').convert(payload);
}

/// 生成内容文本。
String buildMessageExport({
  required MessageExportFormat format,
  required String channelName,
  String? serverName,
  required List<ChatMessage> messages,
  required DateTime exportedAt,
}) {
  switch (format) {
    case MessageExportFormat.markdown:
      return buildMarkdownExport(
        channelName: channelName,
        serverName: serverName,
        messages: messages,
        exportedAt: exportedAt,
      );
    case MessageExportFormat.json:
      return buildJsonExport(
        channelName: channelName,
        serverName: serverName,
        messages: messages,
        exportedAt: exportedAt,
      );
  }
}

/// 文件名中只保留字母、数字、汉字与短横线。
String sanitizeExportName(String raw) {
  final String cleaned =
      raw.trim().replaceAll(RegExp(r'[^\w\u4e00-\u9fa5-]+'), '-');
  final String trimmed = cleaned.replaceAll(RegExp(r'-+'), '-');
  final String result = trimmed.replaceAll(RegExp(r'^-|-$'), '');
  return result.isEmpty ? 'channel' : result;
}

String _two(int value) => value.toString().padLeft(2, '0');

/// `zfvoice-频道-20261226-160000.md`
String exportFileName({
  required String channelName,
  required MessageExportFormat format,
  required DateTime exportedAt,
}) {
  final DateTime local = exportedAt.toLocal();
  final String stamp = '${local.year}${_two(local.month)}${_two(local.day)}'
      '-${_two(local.hour)}${_two(local.minute)}${_two(local.second)}';
  return 'zfvoice-${sanitizeExportName(channelName)}-$stamp.${format.extension}';
}

/// 写入导出文件并返回该文件；目录不存在时自动创建。
Future<File> writeMessageExport({
  required Directory directory,
  required MessageExportFormat format,
  required String channelName,
  String? serverName,
  required List<ChatMessage> messages,
  DateTime? exportedAt,
}) async {
  final DateTime now = exportedAt ?? DateTime.now();
  if (!await directory.exists()) {
    await directory.create(recursive: true);
  }
  final File file = File(
    '${directory.path}${Platform.pathSeparator}'
    '${exportFileName(channelName: channelName, format: format, exportedAt: now)}',
  );
  return file.writeAsString(
    buildMessageExport(
      format: format,
      channelName: channelName,
      serverName: serverName,
      messages: messages,
      exportedAt: now,
    ),
    flush: true,
  );
}