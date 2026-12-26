import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/attachment_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

import 'controller_test_support.dart';

const String kChannelId = '019a0000-0000-7000-8000-000000000004';
const String kAttachmentId = '019a0000-0000-7000-8000-000000000006';

Map<String, Object?> hostSessionBody(int totalBytes) {
  return <String, Object?>{
    'uploadSessionId': '019a0000-0000-7000-8000-000000000007',
    'serverId': '019a0000-0000-7000-8000-000000000003',
    'channelId': kChannelId,
    'uploaderId': '019a0000-0000-7000-8000-000000000001',
    'status': 'active',
    'maxBytes': 5000000000,
    'chunkSize': 1048576,
    'totalBytes': totalBytes,
    'uploadedBytes': 0,
    'receivedChunkIndexes': <int>[],
    'createdAt': '2026-12-25T08:05:00.000000000Z',
    'expiresAt': '2026-12-25T09:00:00Z',
  };
}

Map<String, Object?> deletableAttachment() {
  final Map<String, Object?> attachment =
      Map<String, Object?>.from(loadExampleJson('attachment'));
  attachment['downloadUrl'] =
      'https://voice.example.com/v1/host/attachments/$kAttachmentId';
  return attachment;
}

void main() {
  group('AttachmentController', () {
    late Directory tempDir;
    late File file;
    final int totalBytes = 1048576 + 512;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('zfvoice-attachment-test');
      file = File('${tempDir.path}/notes.bin');
      file.writeAsBytesSync(Uint8List(totalBytes));
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('流式分块上传并返回附件 ID', () async {
      final List<String> hostPaths = <String>[];
      final FakeTransport hostTransport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          hostPaths.add('${request.method} ${request.uri.path}');
          if (request.method == 'POST' &&
              request.uri.path == '/v1/host/uploads') {
            return jsonResponse(hostSessionBody(totalBytes));
          }
          if (request.method == 'PUT') {
            final int chunkIndex = int.parse(request.uri.pathSegments.last);
            return jsonResponse(<String, Object?>{
              'chunkIndex': chunkIndex,
              'chunkSizeBytes': request.bodyBytes?.length ?? 0,
              'uploadedBytes': totalBytes,
            });
          }
          return jsonResponse(loadExampleJson('uploadCompleteResult'));
        },
      );

      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (ApiHttpRequest request) =>
              jsonResponse(loadExampleJson('uploadAuthorization')),
        ),
        transport: hostTransport,
      );

      final String? attachmentId = await controller.upload(
        channelId: kChannelId,
        filePath: file.path,
      );

      expect(attachmentId, kAttachmentId);
      expect(controller.actionBusy, isFalse);
      expect(hostPaths.first, 'POST /v1/host/uploads');
      expect(
        hostPaths.where((String p) => p.startsWith('PUT')),
        hasLength(2),
        reason: '1 MiB 分块应拆成 2 个 PUT',
      );
      expect(
          hostPaths.last,
          'POST /v1/host/uploads/'
          '019a0000-0000-7000-8000-000000000007/complete');
    });

    test('文件不存在时返回 io_error 且不发请求', () async {
      int requests = 0;
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            requests += 1;
            return jsonResponse(loadExampleJson('uploadAuthorization'));
          },
        ),
      );

      final String? attachmentId = await controller.upload(
        channelId: kChannelId,
        filePath: '${tempDir.path}/missing.bin',
      );

      expect(attachmentId, isNull);
      expect(controller.status, ViewStatus.error);
      expect(controller.error?.code, ContractErrorCodes.ioError);
      expect(requests, 0);
    });

    test('下载地址不是主机数据面形状时如实报错', () async {
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (ApiHttpRequest request) =>
              jsonResponse(loadExampleJson('attachment')),
        ),
      );

      final bool ok = await controller.preview(kAttachmentId);

      expect(ok, isFalse);
      expect(controller.error?.code, ContractErrorCodes.forbidden);
      expect(controller.errorText, contains('附件下载地址缺失或不符合主机数据面契约'));
    });

    test('下载地址携带 download_token 时优先作为下载凭据', () async {
      final Map<String, Object?> attachment =
          Map<String, Object?>.from(loadExampleJson('attachment'));
      attachment['downloadUrl'] =
          'https://voice.example.com/v1/host/attachments/$kAttachmentId'
          '?download_token=host-issued-download-token';
      String? authHeader;
      final FakeTransport hostTransport = FakeTransport(
        onSend: (ApiHttpRequest request) =>
            jsonResponse(loadExampleJson('uploadSession')),
        onOpen: (ApiHttpRequest request) {
          authHeader = request.headers[ContractHeaders.authorization];
          return streamResponse(
            statusCode: 200,
            headers: <String, String>{'content-type': 'text/plain'},
            chunks: <List<int>>[
              <int>[104, 105],
            ],
          );
        },
      );

      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (ApiHttpRequest request) => jsonResponse(attachment),
        ),
        transport: hostTransport,
      );

      final bool ok = await controller.preview(kAttachmentId);

      expect(ok, isTrue);
      expect(authHeader, 'Bearer host-issued-download-token');
      expect(controller.error, isNull);
    });

    test('主机数据面下载地址按 Range 预览前 1 KB', () async {
      final Map<String, Object?> attachment =
          Map<String, Object?>.from(loadExampleJson('attachment'));
      attachment['downloadUrl'] =
          'https://voice.example.com/v1/host/attachments/$kAttachmentId';
      String? rangeHeader;
      String? authHeader;
      final FakeTransport hostTransport = FakeTransport(
        onSend: (ApiHttpRequest request) =>
            jsonResponse(loadExampleJson('uploadSession')),
        onOpen: (ApiHttpRequest request) {
          rangeHeader = request.headers[ContractHeaders.range];
          authHeader = request.headers[ContractHeaders.authorization];
          return streamResponse(
            statusCode: 206,
            headers: <String, String>{
              'content-type': 'application/pdf',
              'content-range': 'bytes 0-1023/5000000000',
            },
            chunks: <List<int>>[
              List<int>.filled(1024, 65),
            ],
          );
        },
      );

      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (ApiHttpRequest request) => jsonResponse(attachment),
        ),
        transport: hostTransport,
      );

      final bool ok = await controller.preview(kAttachmentId);

      expect(ok, isTrue);
      expect(rangeHeader, 'bytes=0-1023');
      expect(
        authHeader,
        'Bearer $kExampleSessionToken',
        reason: '地址未携带 download_token 时回退会话令牌',
      );
      expect(controller.previewLength, 1024);
      expect(controller.previewPartial, isTrue);
      expect(controller.previewContentType, 'application/pdf');
    });

    test('删除附件：读取响应头删除令牌直连主机，并清理预览状态', () async {
      const String deleteToken = 'eyJ0eXAiOiJkZWxldGUifQ.c2lnbmF0dXJl';
      final List<ApiHttpRequest> workerRequests = <ApiHttpRequest>[];
      final List<ApiHttpRequest> hostRequests = <ApiHttpRequest>[];
      final FakeTransport hostTransport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          hostRequests.add(request);
          return jsonResponse(null, statusCode: 204);
        },
        onOpen: (ApiHttpRequest request) {
          hostRequests.add(request);
          return streamResponse(
            statusCode: 200,
            headers: <String, String>{'content-type': 'text/plain'},
            chunks: <List<int>>[
              <int>[104, 105],
            ],
          );
        },
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            workerRequests.add(request);
            return jsonResponse(
              deletableAttachment(),
              headers: const <String, String>{
                'x-attachment-delete-token': deleteToken
              },
            );
          },
        ),
        transport: hostTransport,
      );

      expect(await controller.preview(kAttachmentId), isTrue);
      expect(controller.previewLength, 2);

      final bool deleted = await controller.delete(kAttachmentId);

      expect(deleted, isTrue);
      expect(controller.lastDeletedAttachmentId, kAttachmentId);
      expect(controller.previewLength, isNull);
      expect(controller.previewContentType, isNull);
      expect(controller.previewPartial, isFalse);
      expect(controller.actionBusy, isFalse);
      expect(controller.error, isNull);
      expect(
        workerRequests.map((ApiHttpRequest r) => '${r.method} ${r.uri.path}'),
        everyElement('GET /v1/attachments/$kAttachmentId'),
      );
      final ApiHttpRequest deleteRequest =
          hostRequests.lastWhere((ApiHttpRequest r) => r.method == 'DELETE');
      expect(deleteRequest.uri.path, '/v1/host/attachments/$kAttachmentId');
      expect(deleteRequest.headers[ContractHeaders.authorization],
          'Bearer $deleteToken');
      expect(deleteRequest.uri.queryParameters.containsKey('download_token'),
          isFalse);
    });

    test('无删除令牌响应头时返回 forbidden 且不访问主机', () async {
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(null, statusCode: 204),
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(deletableAttachment()),
        ),
        transport: hostTransport,
      );

      final bool ok = await controller.delete(kAttachmentId);

      expect(ok, isFalse);
      expect(controller.status, ViewStatus.error);
      expect(controller.error?.code, ContractErrorCodes.forbidden);
      expect(controller.errorText, contains('无权删除'));
      expect(controller.actionBusy, isFalse);
      expect(controller.lastDeletedAttachmentId, isNull);
      expect(hostTransport.requests, isEmpty);
    });

    test('下载地址不符合主机数据面形状时删除如实报错且不访问主机', () async {
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(null, statusCode: 204),
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(
            loadExampleJson('attachment'),
            headers: const <String, String>{
              'x-attachment-delete-token': 'tok.sig'
            },
          ),
        ),
        transport: hostTransport,
      );

      final bool ok = await controller.delete(kAttachmentId);

      expect(ok, isFalse);
      expect(controller.error?.code, ContractErrorCodes.forbidden);
      expect(controller.errorText, contains('附件下载地址缺失或不符合主机数据面契约'));
      expect(hostTransport.requests, isEmpty);
    });

    test('主机拒绝删除时如实返回错误', () async {
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(
          <String, Object?>{
            'error': <String, Object?>{
              'code': 'not_found',
              'message': 'Attachment not found'
            },
          },
          statusCode: 404,
        ),
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(
            deletableAttachment(),
            headers: const <String, String>{
              'x-attachment-delete-token': 'tok.sig'
            },
          ),
        ),
        transport: hostTransport,
      );

      final bool ok = await controller.delete(kAttachmentId);

      expect(ok, isFalse);
      expect(controller.status, ViewStatus.error);
      expect(controller.error?.code, ContractErrorCodes.notFound);
      expect(controller.actionBusy, isFalse);
      expect(controller.lastDeletedAttachmentId, isNull);
    });

    test('完整下载写入文件并校验 SHA-256', () async {
      final List<int> payload = List<int>.generate(12, (int i) => 65 + i);
      final String hash =
          await sha256HexOfStream(Stream<List<int>>.value(payload));
      final Map<String, Object?> attachment = deletableAttachment()
        ..['filename'] = 'notes.txt'
        ..['sizeBytes'] = payload.length
        ..['sha256Hex'] = hash;
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(loadExampleJson('uploadSession')),
        onOpen: (_) => streamResponse(
          statusCode: 200,
          headers: <String, String>{'content-type': 'text/plain'},
          chunks: <List<int>>[payload],
        ),
      );
      final Directory downloads = Directory('${tempDir.path}/downloads');
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(attachment),
        ),
        transport: hostTransport,
        downloadDirectoryProvider: () async => downloads,
      );

      final String? path = await controller.download(kAttachmentId);

      expect(path, isNotNull);
      expect(path!.split(Platform.pathSeparator).last, 'notes.txt');
      expect(await File(path).readAsBytes(), payload);
      expect(controller.lastDownloadPath, path);
      expect(controller.downloadedBytes, payload.length);
      expect(controller.downloadProgress, 1);
      expect(controller.downloading, isFalse);
      expect(controller.actionBusy, isFalse);
    });

    test('存在 .part 时按 Range 断点续传', () async {
      final List<int> payload = List<int>.generate(12, (int i) => 65 + i);
      final String hash =
          await sha256HexOfStream(Stream<List<int>>.value(payload));
      final Map<String, Object?> attachment = deletableAttachment()
        ..['filename'] = 'notes.txt'
        ..['sizeBytes'] = payload.length
        ..['sha256Hex'] = hash;
      final Directory downloads = Directory('${tempDir.path}/downloads')
        ..createSync(recursive: true);
      File('${downloads.path}${Platform.pathSeparator}notes.txt.part')
          .writeAsBytesSync(payload.sublist(0, 6));
      String? rangeHeader;
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(loadExampleJson('uploadSession')),
        onOpen: (ApiHttpRequest request) {
          rangeHeader = request.headers[ContractHeaders.range];
          return streamResponse(
            statusCode: 206,
            headers: <String, String>{
              'content-type': 'text/plain',
              'content-range': 'bytes 6-11/12',
            },
            chunks: <List<int>>[payload.sublist(6)],
          );
        },
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(attachment),
        ),
        transport: hostTransport,
        downloadDirectoryProvider: () async => downloads,
      );

      final String? path = await controller.download(kAttachmentId);

      expect(rangeHeader, 'bytes=6-');
      expect(path, isNotNull);
      expect(await File(path!).readAsBytes(), payload);
    });

    test('完整 .part 已存在时校验后直接落盘，不再请求主机', () async {
      final List<int> payload = List<int>.generate(10, (int i) => 70 + i);
      final String hash =
          await sha256HexOfStream(Stream<List<int>>.value(payload));
      final Map<String, Object?> attachment = deletableAttachment()
        ..['filename'] = 'done.txt'
        ..['sizeBytes'] = payload.length
        ..['sha256Hex'] = hash;
      final Directory downloads = Directory('${tempDir.path}/downloads')
        ..createSync(recursive: true);
      File('${downloads.path}${Platform.pathSeparator}done.txt.part')
          .writeAsBytesSync(payload);
      int opens = 0;
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(loadExampleJson('uploadSession')),
        onOpen: (_) {
          opens += 1;
          return streamResponse(statusCode: 200, chunks: <List<int>>[]);
        },
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(attachment),
        ),
        transport: hostTransport,
        downloadDirectoryProvider: () async => downloads,
      );

      final String? path = await controller.download(kAttachmentId);

      expect(path, isNotNull);
      expect(opens, 0);
      expect(await File(path!).readAsBytes(), payload);
      expect(
        File('${downloads.path}${Platform.pathSeparator}done.txt.part')
            .existsSync(),
        isFalse,
      );
    });

    test('断点续传后取消下载：保留 .part 供下次继续', () async {
      final List<int> payload = List<int>.generate(12, (int i) => 65 + i);
      final String hash =
          await sha256HexOfStream(Stream<List<int>>.value(payload));
      final Map<String, Object?> attachment = deletableAttachment()
        ..['filename'] = 'cancel-me.txt'
        ..['sizeBytes'] = payload.length
        ..['sha256Hex'] = hash;
      final Directory downloads = Directory('${tempDir.path}/downloads');
      final StreamController<List<int>> body = StreamController<List<int>>();
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(loadExampleJson('uploadSession')),
        onOpen: (_) => ApiHttpStreamResponse(
          statusCode: 200,
          headers: <String, String>{'content-type': 'text/plain'},
          body: body.stream,
          cancel: () async {},
        ),
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(attachment),
        ),
        transport: hostTransport,
        downloadDirectoryProvider: () async => downloads,
      );

      final Future<String?> pending = controller.download(kAttachmentId);
      body.add(payload.sublist(0, 4));
      for (int i = 0; i < 20 && controller.downloadedBytes < 4; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(controller.downloadedBytes, 4);
      expect(controller.downloading, isTrue);

      controller.cancelDownload();
      expect(controller.downloadCancelRequested, isTrue);
      body.add(payload.sublist(4, 8));
      await body.close();

      final String? path = await pending;

      expect(path, isNull);
      expect(controller.lastDownloadCancelled, isTrue);
      expect(controller.downloading, isFalse);
      expect(controller.actionBusy, isFalse);
      expect(controller.errorText, isNull, reason: '取消不是错误');
      expect(
        File('${downloads.path}${Platform.pathSeparator}cancel-me.txt.part')
            .existsSync(),
        isTrue,
        reason: '保留断点文件以便续传',
      );
    });

    test('主机返回的 Range 起点不一致时失败，避免拼接损坏文件', () async {
      final List<int> payload = List<int>.generate(12, (int i) => 65 + i);
      final String hash =
          await sha256HexOfStream(Stream<List<int>>.value(payload));
      final Map<String, Object?> attachment = deletableAttachment()
        ..['filename'] = 'notes.txt'
        ..['sizeBytes'] = payload.length
        ..['sha256Hex'] = hash;
      final Directory downloads = Directory('${tempDir.path}/downloads')
        ..createSync(recursive: true);
      File('${downloads.path}${Platform.pathSeparator}notes.txt.part')
          .writeAsBytesSync(payload.sublist(0, 6));
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(loadExampleJson('uploadSession')),
        onOpen: (_) => streamResponse(
          statusCode: 206,
          headers: <String, String>{'content-range': 'bytes 0-5/12'},
          chunks: <List<int>>[payload.sublist(0, 6)],
        ),
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(attachment),
        ),
        transport: hostTransport,
        downloadDirectoryProvider: () async => downloads,
      );

      final String? path = await controller.download(kAttachmentId);

      expect(path, isNull);
      expect(controller.error?.code, ContractErrorCodes.invalidResponse);
      expect(controller.errorText, contains('Range 起点'));
    });

    test('SHA-256 不匹配时失败并删除临时文件', () async {
      final List<int> payload = List<int>.filled(8, 66);
      final Map<String, Object?> attachment = deletableAttachment()
        ..['filename'] = 'broken.bin'
        ..['sizeBytes'] = payload.length
        ..['sha256Hex'] = List<String>.filled(64, 'a').join();
      final Directory downloads = Directory('${tempDir.path}/downloads');
      final FakeTransport hostTransport = FakeTransport(
        onSend: (_) => jsonResponse(loadExampleJson('uploadSession')),
        onOpen: (_) => streamResponse(
          statusCode: 200,
          headers: <String, String>{'content-type': 'application/octet-stream'},
          chunks: <List<int>>[payload],
        ),
      );
      final AttachmentController controller = AttachmentController(
        await loggedInController(
          onSend: (_) => jsonResponse(attachment),
        ),
        transport: hostTransport,
        downloadDirectoryProvider: () async => downloads,
      );

      final String? path = await controller.download(kAttachmentId);

      expect(path, isNull);
      expect(controller.errorText, contains('SHA-256'));
      expect(
        File('${downloads.path}${Platform.pathSeparator}broken.bin.part')
            .existsSync(),
        isFalse,
      );
    });
  });

  group('safeAttachmentFilename', () {
    test('去除路径与非法字符，空名回退 attachment', () {
      expect(safeAttachmentFilename('../../etc/passwd'), 'passwd');
      expect(safeAttachmentFilename(r'C:\temp\a:b?.txt'), 'a_b_.txt');
      expect(safeAttachmentFilename('   '), 'attachment');
      expect(safeAttachmentFilename('..'), 'attachment');
    });
  });

  group('deriveHostUploadsUrl', () {
    test('匹配主机数据面地址时推导上传端点', () {
      expect(
        deriveHostUploadsUrl(
          'https://voice.example.com/v1/host/attachments/$kAttachmentId',
          kAttachmentId,
        ),
        'https://voice.example.com/v1/host/uploads',
      );
    });

    test('附件 ID 不匹配或路径形状不同则返回 null', () {
      expect(
        deriveHostUploadsUrl(
          'https://voice.example.com/v1/attachments/$kAttachmentId',
          kAttachmentId,
        ),
        isNull,
      );
      expect(
        deriveHostUploadsUrl(
          'https://voice.example.com/v1/host/attachments/other-id',
          kAttachmentId,
        ),
        isNull,
      );
    });
  });

  group('extractDownloadToken', () {
    test('提取 download_token 查询参数', () {
      expect(
        extractDownloadToken(
          'https://voice.example.com/v1/host/attachments/$kAttachmentId'
          '?download_token=abc.def',
        ),
        'abc.def',
      );
    });

    test('缺失、为空或地址非法时返回 null', () {
      expect(
        extractDownloadToken(
          'https://voice.example.com/v1/host/attachments/$kAttachmentId',
        ),
        isNull,
      );
      expect(
        extractDownloadToken(
          'https://voice.example.com/v1/host/attachments/$kAttachmentId'
          '?download_token=',
        ),
        isNull,
      );
      expect(extractDownloadToken('not a uri %'), isNull);
    });
  });

  group('guessMimeType', () {
    test('按扩展名推断，未知扩展名回退二进制流', () {
      expect(guessMimeType('a.png'), 'image/png');
      expect(guessMimeType('a.PDF'), 'application/pdf');
      expect(guessMimeType('noext'), 'application/octet-stream');
    });
  });
}
