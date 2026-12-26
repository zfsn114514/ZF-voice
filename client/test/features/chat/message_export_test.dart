/// 聊天记录导出：时间顺序、Markdown/JSON 内容与文件名。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/chat/message_export.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';

import '../../state/controller_test_support.dart';

ChatMessage message({
  required String id,
  required String content,
  required DateTime createdAt,
  String? sender,
  bool deleted = false,
}) {
  final Map<String, Object?> json = loadExampleJson('message')
    ..['messageId'] = id
    ..['content'] = content
    ..['senderDisplayName'] = sender
    ..['createdAt'] = createdAt.toUtc().toIso8601String();
  if (deleted) {
    json['deletedAt'] = createdAt.toUtc().toIso8601String();
  }
  return ChatMessage.fromJson(json);
}

void main() {
  final ChatMessage older = message(
    id: '019a0000-0000-7000-8000-0000000000a1',
    content: '早上好',
    createdAt: DateTime.utc(2026, 12, 20, 1),
    sender: '小明',
  );
  final ChatMessage newer = message(
    id: '019a0000-0000-7000-8000-0000000000a2',
    content: '晚上好',
    createdAt: DateTime.utc(2026, 12, 20, 12),
    sender: '小红',
  );

  test('Markdown 按时间正序并标注删除消息', () {
    final ChatMessage removed = message(
      id: '019a0000-0000-7000-8000-0000000000a3',
      content: '被删除的内容',
      createdAt: DateTime.utc(2026, 12, 20, 13),
      sender: '小明',
      deleted: true,
    );
    final String markdown = buildMarkdownExport(
      channelName: '闲聊',
      serverName: 'ZFSN',
      messages: <ChatMessage>[removed, newer, older],
      exportedAt: DateTime.utc(2026, 12, 26, 8),
    );

    expect(markdown, contains('# 闲聊 聊天记录'));
    expect(markdown, contains('- 服务器：ZFSN'));
    expect(markdown, contains('- 消息数：3'));
    expect(markdown.indexOf('早上好'), lessThan(markdown.indexOf('晚上好')));
    expect(markdown, contains('_（消息已删除）_'));
    expect(markdown, isNot(contains('被删除的内容')));
  });

  test('JSON 导出包含元信息与正序消息', () {
    final Map<String, Object?> payload =
        jsonDecode(buildJsonExport(
              channelName: '闲聊',
              messages: <ChatMessage>[newer, older],
              exportedAt: DateTime.utc(2026, 12, 26, 8),
            ))
            as Map<String, Object?>;

    expect(payload['channelName'], '闲聊');
    expect(payload['messageCount'], 2);
    expect(payload['retentionDays'], 90);
    final List<Object?> messages = payload['messages']! as List<Object?>;
    expect((messages.first! as Map<String, Object?>)['content'], '早上好');
    expect((messages.last! as Map<String, Object?>)['content'], '晚上好');
  });

  test('文件名过滤非法字符并带时间戳', () {
    expect(
      exportFileName(
        channelName: '# general / 闲聊 ',
        format: MessageExportFormat.markdown,
        exportedAt: DateTime(2026, 12, 26, 16, 5, 9),
      ),
      'zfvoice-general-闲聊-20261226-160509.md',
    );
    expect(
      exportFileName(
        channelName: '   ',
        format: MessageExportFormat.json,
        exportedAt: DateTime(2026, 1, 2, 3, 4, 5),
      ),
      'zfvoice-channel-20260102-030405.json',
    );
  });

  test('写入文件时自动创建目录', () async {
    final Directory root =
        await Directory.systemTemp.createTemp('zfvoice-export-unit');
    addTearDown(() => root.delete(recursive: true));
    final Directory target =
        Directory('${root.path}${Platform.pathSeparator}nested');

    final File file = await writeMessageExport(
      directory: target,
      format: MessageExportFormat.json,
      channelName: '闲聊',
      messages: <ChatMessage>[older],
      exportedAt: DateTime(2026, 12, 26, 16, 5, 9),
    );

    expect(await file.exists(), isTrue);
    expect(file.path, endsWith('zfvoice-闲聊-20261226-160509.json'));
    expect(await file.readAsString(), contains('"messageCount": 1'));
  });
}