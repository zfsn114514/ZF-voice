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
          if (request.method == 'POST' && request.uri.path == '/v1/host/uploads') {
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
      expect(hostPaths.last, 'POST /v1/host/uploads/'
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
