/// 频道页导出入口：写入临时目录并在无消息时提示。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/voice/voice_sound_player.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/channel_page.dart';

import '../features/voice/voice_test_support.dart';
import '../state/controller_test_support.dart';

const String kChannelId = '019a0000-0000-7000-8000-000000000004';

Channel channel() {
  return Channel.fromJson(<String, Object?>{
    'channelId': kChannelId,
    'serverId': '019a0000-0000-7000-8000-000000000003',
    'name': '闲聊',
    'topic': 'Voice and chat',
    'visibility': 'public',
    'passwordRequired': false,
    'whitelistEnabled': false,
    'maxMembers': 50,
    'createdBy': '019a0000-0000-7000-8000-000000000001',
    'createdAt': '2026-12-25T08:00:00.000000000Z',
    'updatedAt': '2026-12-25T08:05:00.000000000Z',
  });
}

Future<void> pumpChannel(
  WidgetTester tester, {
  required AppSessionController session,
  required Future<Directory> Function() exportDirectory,
}) async {
  tester.view.physicalSize = const Size(1200, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: ChannelPage(
        session: session,
        serverId: '019a0000-0000-7000-8000-000000000003',
        channel: channel(),
        voiceGateway: FakeVoiceGateway.new,
        voiceSoundPlayer: SilentVoiceSoundPlayer(),
        exportDirectoryProvider: exportDirectory,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('导出 JSON 写入文件并提示路径', (WidgetTester tester) async {
    final Directory directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('zfvoice-chat-export'),
    ))!;
    addTearDown(() async {
      try {
        await directory.delete(recursive: true);
      } on FileSystemException {
        // Windows 上异步写入的句柄可能稍后才释放，临时目录可留给系统清理。
      }
    });

    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) {
        if (request.method == 'GET' &&
            request.uri.path == '/v1/channels/$kChannelId/messages') {
          return jsonResponse(pageBody(<Object?>[
            loadExampleJson('message')..['content'] = '导出这一条',
          ]));
        }
        return errorResponse('not_found', 'unexpected', statusCode: 404);
      },
    );
    addTearDown(session.dispose);

    await pumpChannel(
      tester,
      session: session,
      exportDirectory: () async => directory,
    );

    expect(find.text('导出这一条'), findsOneWidget);
    await tester.tap(find.byKey(const Key('chat-export-menu')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('chat-export-json')));
    await tester.pump();
    for (int i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump();
      if (find.textContaining('已导出').evaluate().isNotEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();

    expect(find.textContaining('已导出 1 条消息到'), findsOneWidget);
    final List<FileSystemEntity> files =
        (await tester.runAsync(() => directory.list().toList()))!;
    expect(files, hasLength(1));
    final String content = (await tester.runAsync(
      () => File(files.single.path).readAsString(),
    ))!;
    expect(content, contains('"channelName": "闲聊"'));
    expect(content, contains('导出这一条'));
  });

  testWidgets('没有消息时提示且不写文件', (WidgetTester tester) async {
    final Directory directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('zfvoice-chat-export-empty'),
    ))!;
    addTearDown(() => directory.delete(recursive: true));

    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) =>
          jsonResponse(pageBody(<Object?>[])),
    );
    addTearDown(session.dispose);

    await pumpChannel(
      tester,
      session: session,
      exportDirectory: () async => directory,
    );

    await tester.tap(find.byKey(const Key('chat-export-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('chat-export-markdown')));
    await tester.pumpAndSettle();

    expect(find.text('暂无消息可导出'), findsOneWidget);
    final List<FileSystemEntity> files =
        (await tester.runAsync(() => directory.list().toList()))!;
    expect(files, isEmpty);
  });
}