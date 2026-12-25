import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';

import 'test_support.dart';

const String _uploadUrl = 'https://voice.example.com/v1/host/uploads';
const String _uploadToken = 'upload-token-example-0123456789abcdef';
const String _sessionToken = 'opaque-session-token-example-0123456789abcdef';
const String _uploadSessionId = '019a0000-0000-7000-8000-000000000007';
const String _attachmentId = '019a0000-0000-7000-8000-000000000006';
const String _sha = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

void expectFailureCode<T>(Result<T> result, String expectedCode) {
  if (result is ResultSuccess<T>) {
    fail('期望失败（$expectedCode），实际成功');
  }
  final ResultFailure<T> failure = result as ResultFailure<T>;
  expect(failure.error.code, expectedCode, reason: failure.error.message);
}

void expectSuccess<T>(Result<T> result, String label) {
  if (result is ResultFailure<T>) {
    fail('$label 期望成功，实际失败: ${result.error.code} ${result.error.message}');
  }
  expect(result.isSuccess, isTrue, reason: label);
}

Map<String, Object?> _uploadSessionJson({
  String status = 'active',
  int chunkSize = 1048576,
  int? totalBytes = 1048586,
  int uploadedBytes = 0,
  List<int> receivedChunkIndexes = const <int>[],
  String sessionId = _uploadSessionId,
}) {
  return <String, Object?>{
    'uploadSessionId': sessionId,
    'serverId': '019a0000-0000-7000-8000-000000000003',
    'channelId': '019a0000-0000-7000-8000-000000000004',
    'uploaderId': '019a0000-0000-7000-8000-000000000001',
    'status': status,
    'maxBytes': 5000000000,
    'chunkSize': chunkSize,
    'totalBytes': totalBytes,
    'uploadedBytes': uploadedBytes,
    'receivedChunkIndexes': receivedChunkIndexes,
    'createdAt': '2026-12-25T08:05:00Z',
    'expiresAt': '2026-12-25T09:00:00Z',
  };
}

Map<String, Object?> _chunkResultJson(int index, int size, int uploaded) => <String, Object?>{
      'chunkIndex': index,
      'chunkSizeBytes': size,
      'uploadedBytes': uploaded,
    };

Map<String, Object?> _envelope(String code, String message) => <String, Object?>{
      'error': <String, Object?>{'code': code, 'message': message},
    };

List<int> _jsonBytes(Object? value) => utf8.encode(jsonEncode(value));

void main() {
  group('HostDataClient 上传数据面', () {
    test('createUploadSession 发送幂等键、上传令牌与契约请求体', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(loadExampleJson('uploadSession'), statusCode: 201),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      const String explicitKey = '019a0000-0000-7000-8000-0000000000f9';
      final Result<UploadSession> result = await host.createUploadSession(
        const CreateUploadSessionRequest(
          filename: 'notes.pdf',
          mimeType: 'application/pdf',
          totalBytes: 5000000000,
          sha256Hex: _sha,
        ),
        idempotencyKey: explicitKey,
      );
      expectSuccess(result, 'createUploadSession');
      final UploadSession session = (result as ResultSuccess<UploadSession>).value;
      expect(session.status, UploadSessionStatus.active);
      expect(session.receivedChunkIndexes, <int>[0, 1]);

      final ApiHttpRequest request = transport.lastRequest;
      expect(request.method, 'POST');
      expect(request.uri.toString(), 'https://voice.example.com/v1/host/uploads');
      expect(request.headers['Authorization'], 'Bearer $_uploadToken');
      expect(request.headers['Idempotency-Key'], explicitKey);
      expect(request.headers['X-Protocol-Version'], '1');
      expect(isUuidV7(request.headers['X-Request-Id']!), isTrue);
      expect(request.headers['Content-Type'], 'application/json; charset=utf-8');
      expect(decodeJsonBody(request), loadExampleJson('reqCreateUploadSession'));
    });

    test('分块 PUT 携带 X-Chunk-Sha256、原始字节且不使用幂等键', () async {
      final List<int> bytes = 'hello chunk'.codeUnits;
      final String chunkSha = sha256Hex(bytes);
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(_chunkResultJson(1, bytes.length, 1048576 + bytes.length)),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      final Result<UploadChunkResult> result = await host.uploadChunk(
        _uploadSessionId,
        1,
        bytes,
        sha256Hex: chunkSha,
      );
      expectSuccess(result, 'uploadChunk');
      expect((result as ResultSuccess<UploadChunkResult>).value.uploadedBytes, 1048576 + bytes.length);

      final ApiHttpRequest request = transport.lastRequest;
      expect(request.method, 'PUT');
      expect(
        request.uri.toString(),
        'https://voice.example.com/v1/host/uploads/$_uploadSessionId/chunks/1',
      );
      expect(request.headers['Authorization'], 'Bearer $_uploadToken');
      expect(request.headers['X-Chunk-Sha256'], chunkSha);
      expect(request.headers['Content-Type'], 'application/octet-stream');
      expect(request.headers.containsKey('Idempotency-Key'), isFalse);
      expect(request.bodyBytes, bytes);
    });

    test('get / abort / complete / delete 的路径与凭据', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String path = request.uri.path;
          if (request.method == 'GET' && path == '/v1/host/uploads/$_uploadSessionId') {
            return jsonResponse(_uploadSessionJson());
          }
          if (request.method == 'DELETE' && path == '/v1/host/uploads/$_uploadSessionId') {
            return jsonResponse(null, statusCode: 204);
          }
          if (request.method == 'POST' && path == '/v1/host/uploads/$_uploadSessionId/complete') {
            return jsonResponse(loadExampleJson('uploadCompleteResult'));
          }
          if (request.method == 'DELETE' && path == '/v1/host/attachments/$_attachmentId') {
            return jsonResponse(null, statusCode: 204);
          }
          throw StateError('未预置路由: ${request.method} $path');
        },
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        attachmentToken: () => _sessionToken,
        transport: transport,
      );

      expectSuccess(await host.getUploadSession(_uploadSessionId), 'getUploadSession');
      expect(transport.lastRequest.method, 'GET');
      expect(transport.lastRequest.headers['Authorization'], 'Bearer $_uploadToken');

      expectSuccess(await host.abortUpload(_uploadSessionId), 'abortUpload');
      expect(transport.lastRequest.method, 'DELETE');
      expect(transport.lastRequest.headers['Authorization'], 'Bearer $_uploadToken');

      final Result<UploadCompleteResult> complete = await host.completeUpload(
        _uploadSessionId,
        const CompleteUploadRequest(
          totalBytes: 5000000000,
          sha256Hex: _sha,
          filename: 'notes.pdf',
          mimeType: 'application/pdf',
        ),
      );
      expectSuccess(complete, 'completeUpload');
      final ApiHttpRequest completeRequest = transport.lastRequest;
      expect(completeRequest.method, 'POST');
      expect(isUuidV7(completeRequest.headers['Idempotency-Key']!), isTrue);
      expect(completeRequest.headers['Authorization'], 'Bearer $_uploadToken');
      expect(decodeJsonBody(completeRequest), loadExampleJson('reqCompleteUpload'));

      expectSuccess(await host.deleteAttachment(_attachmentId), 'deleteAttachment');
      final ApiHttpRequest deleteRequest = transport.lastRequest;
      expect(deleteRequest.method, 'DELETE');
      expect(deleteRequest.uri.path, '/v1/host/attachments/$_attachmentId');
      expect(deleteRequest.headers['Authorization'], 'Bearer $_sessionToken');
    });

    test('deleteAttachment 显式删除令牌覆盖默认凭据，含空白令牌本地拒绝', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(null, statusCode: 204),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        attachmentToken: () => _sessionToken,
        transport: transport,
      );
      const String deleteToken = 'eyJ0eXAiOiJkZWxldGUifQ.c2lnbmF0dXJl';
      expectSuccess(
        await host.deleteAttachment(_attachmentId, deleteToken: deleteToken),
        'deleteAttachment(deleteToken)',
      );
      final ApiHttpRequest request = transport.lastRequest;
      expect(request.method, 'DELETE');
      expect(request.uri.path, '/v1/host/attachments/$_attachmentId');
      expect(request.headers['Authorization'], 'Bearer $deleteToken');
      expect(request.uri.queryParameters.containsKey('download_token'), isFalse);

      final int requestsBefore = transport.requests.length;
      expectFailureCode(
        await host.deleteAttachment(_attachmentId, deleteToken: 'bad token'),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await host.deleteAttachment(_attachmentId, deleteToken: 'bad\ntoken'),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await host.deleteAttachment(_attachmentId, deleteToken: 'a' * 4097),
        ContractErrorCodes.validationError,
      );
      expect(transport.requests.length, requestsBefore, reason: '非法删除令牌不得发出请求');
    });

    test('缺少附件令牌时下载/删除本地返回 unauthorized', () async {
      final FakeTransport transport = FakeTransport(onSend: (_) => jsonResponse(null));
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      expectFailureCode(await host.deleteAttachment(_attachmentId), ContractErrorCodes.unauthorized);
      expectFailureCode(await host.downloadAttachment(_attachmentId), ContractErrorCodes.unauthorized);
      expect(transport.requests, isEmpty);
    });

    test('非法分块索引/摘要/大小返回 validation_error', () async {
      final FakeTransport transport = FakeTransport(onSend: (_) => jsonResponse(null));
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        attachmentToken: () => _sessionToken,
        transport: transport,
      );
      expectFailureCode(await host.uploadChunk('bad-id', 0, <int>[1], sha256Hex: _sha),
          ContractErrorCodes.validationError);
      expectFailureCode(await host.uploadChunk(_uploadSessionId, 597, <int>[1], sha256Hex: _sha),
          ContractErrorCodes.validationError);
      expectFailureCode(await host.uploadChunk(_uploadSessionId, -1, <int>[1], sha256Hex: _sha),
          ContractErrorCodes.validationError);
      expectFailureCode(await host.uploadChunk(_uploadSessionId, 0, <int>[1], sha256Hex: 'BAD'),
          ContractErrorCodes.validationError);
      expectFailureCode(
        await host.uploadChunk(_uploadSessionId, 0, Uint8List(16777217), sha256Hex: _sha),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(await host.abortUpload('x'), ContractErrorCodes.validationError);
      expectFailureCode(
        await host.createUploadSession(
          const CreateUploadSessionRequest(
            filename: '',
            mimeType: 'application/pdf',
            totalBytes: 1,
            sha256Hex: _sha,
          ),
        ),
        ContractErrorCodes.validationError,
      );
      expect(transport.requests, isEmpty);
    });
  });

  group('HostDataClient uploadUrl 解析', () {
    test('拒绝非 https（非回环）与错误路径', () {
      expect(
        () => HostDataClient(uploadUrl: 'http://host.example/v1/host/uploads', uploadToken: _uploadToken),
        throwsArgumentError,
      );
      expect(
        () => HostDataClient(uploadUrl: 'https://host.example/v1/host/upload', uploadToken: _uploadToken),
        throwsArgumentError,
      );
      expect(
        () => HostDataClient(uploadUrl: 'https://user:pw@host.example/v1/host/uploads', uploadToken: _uploadToken),
        throwsArgumentError,
      );
      expect(
        () => HostDataClient(uploadUrl: 'https://host.example/v1/host/uploads?x=1', uploadToken: _uploadToken),
        throwsArgumentError,
      );
      expect(
        () => HostDataClient(uploadUrl: 'http://127.0.0.1:8443/v1/host/uploads', uploadToken: _uploadToken),
        returnsNormally,
      );
    });

    test('保留路径前缀用于附件下载/删除', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(null, statusCode: 204),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: 'https://host.example/gateway/v1/host/uploads',
        uploadToken: _uploadToken,
        attachmentToken: () => _sessionToken,
        transport: transport,
      );
      expectSuccess(await host.deleteAttachment(_attachmentId), 'deleteAttachment');
      expect(transport.lastRequest.uri.path, '/gateway/v1/host/attachments/$_attachmentId');
    });

    test('fromAuthorization 复用授权中的 uploadUrl 与 uploadToken', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(_uploadSessionJson()),
      );
      final UploadAuthorization authorization =
          UploadAuthorization.fromJson(loadExampleJson('uploadAuthorization'));
      final HostDataClient host = HostDataClient.fromAuthorization(
        authorization,
        transport: transport,
      );
      expectSuccess(await host.getUploadSession(_uploadSessionId), 'getUploadSession');
      expect(transport.lastRequest.uri.host, 'voice.example.com');
      expect(transport.lastRequest.headers['Authorization'], 'Bearer ${authorization.uploadToken}');
    });
  });

  group('HostDataClient 下载数据面', () {
    test('Range 下载返回 206 与流式正文及响应头', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(null),
        onOpen: (_) => streamResponse(
          statusCode: 206,
          headers: const <String, String>{
            'accept-ranges': 'bytes',
            'content-range': 'bytes 5-9/100',
            'content-length': '5',
            'content-type': 'application/pdf',
            'content-disposition': 'attachment; filename="notes.pdf"',
            'etag': '"abc123"',
            'x-request-id': '019a0000-0000-7000-8000-0000000000dd',
          },
          chunks: const <List<int>>[
            <int>[1, 2, 3],
            <int>[4, 5],
          ],
        ),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        attachmentToken: () => _sessionToken,
        transport: transport,
      );
      final Result<DownloadResponse> result = await host.downloadAttachment(
        _attachmentId,
        range: const HttpByteRange(start: 5, end: 9),
      );
      expectSuccess(result, 'download range');
      final DownloadResponse download = (result as ResultSuccess<DownloadResponse>).value;
      expect(download.statusCode, 206);
      expect(download.isPartial, isTrue);
      expect(download.contentRange, 'bytes 5-9/100');
      expect(download.acceptRanges, 'bytes');
      expect(download.contentLength, 5);
      expect(download.contentType, 'application/pdf');
      expect(download.contentDisposition, 'attachment; filename="notes.pdf"');
      expect(download.etag, '"abc123"');
      expect(download.meta.requestId, '019a0000-0000-7000-8000-0000000000dd');

      final List<int> body = <int>[];
      await for (final List<int> chunk in download.body) {
        body.addAll(chunk);
      }
      expect(body, <int>[1, 2, 3, 4, 5]);

      final ApiHttpRequest request = transport.lastRequest;
      expect(request.method, 'GET');
      expect(request.uri.toString(), 'https://voice.example.com/v1/host/attachments/$_attachmentId');
      expect(request.headers['Authorization'], 'Bearer $_sessionToken');
      expect(request.headers['Range'], 'bytes=5-9');
      expect(request.headers.containsKey('Idempotency-Key'), isFalse);
    });

    test('完整下载（200）不带 Range 头；HttpByteRange 各种形式', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(null),
        onOpen: (_) => streamResponse(
          statusCode: 200,
          headers: const <String, String>{'content-length': '0'},
        ),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        attachmentToken: () => _sessionToken,
        transport: transport,
      );
      final Result<DownloadResponse> result = await host.downloadAttachment(_attachmentId);
      expectSuccess(result, 'download full');
      final DownloadResponse download = (result as ResultSuccess<DownloadResponse>).value;
      expect(download.statusCode, 200);
      expect(download.isPartial, isFalse);
      expect(download.contentLength, 0);
      expect(transport.lastRequest.headers.containsKey('Range'), isFalse);

      expect(const HttpByteRange.fromOffset(10).toHeaderValue(), 'bytes=10-');
      expect(const HttpByteRange.suffix(100).toHeaderValue(), 'bytes=-100');
      expect(const HttpByteRange(start: 0, end: 0).toHeaderValue(), 'bytes=0-0');
      expect(const HttpByteRange().validationError(), isNotNull);
      expect(const HttpByteRange(start: -1).validationError(), isNotNull);
      expect(const HttpByteRange(start: 9, end: 5).validationError(), isNotNull);
      expect(const HttpByteRange(start: 5, end: 9).validationError(), isNull);
    });

    test('416 与 403 错误信封映射为 ApiFailure', () async {
      int calls = 0;
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(null),
        onOpen: (_) {
          calls += 1;
          if (calls == 1) {
            return streamResponse(
              statusCode: 416,
              headers: const <String, String>{'content-range': 'bytes */100'},
              chunks: <List<int>>[
                _jsonBytes(_envelope('range_not_satisfiable', 'range not satisfiable')),
              ],
            );
          }
          return streamResponse(
            statusCode: 403,
            chunks: <List<int>>[
              _jsonBytes(_envelope('forbidden', 'denied token=secret-value')),
            ],
          );
        },
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        attachmentToken: () => _sessionToken,
        transport: transport,
      );
      final Result<DownloadResponse> range = await host.downloadAttachment(
        _attachmentId,
        range: const HttpByteRange(start: 50, end: 200),
      );
      expectFailureCode(range, ContractErrorCodes.rangeNotSatisfiable);
      final ApiFailure rangeFailure = (range as ResultFailure<DownloadResponse>).error as ApiFailure;
      expect(rangeFailure.statusCode, 416);
      expect(rangeFailure.message, 'range not satisfiable');

      final Result<DownloadResponse> forbidden = await host.downloadAttachment(_attachmentId);
      expectFailureCode(forbidden, ContractErrorCodes.forbidden);
      final ApiFailure forbiddenFailure =
          (forbidden as ResultFailure<DownloadResponse>).error as ApiFailure;
      expect(forbiddenFailure.statusCode, 403);
      expect(forbiddenFailure.message, isNot(contains('secret-value')));
      expect(forbiddenFailure.message, 'denied token=[REDACTED]');
    });

    test('下载传输异常映射为 network_error', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(null),
        onOpen: (_) => throw const ApiTransportException(ApiTransportErrorKind.network),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        attachmentToken: () => _sessionToken,
        transport: transport,
      );
      final Result<DownloadResponse> result = await host.downloadAttachment(_attachmentId);
      expectFailureCode(result, ContractErrorCodes.networkError);
    });
  });

  group('AttachmentUploader 分块上传与续传', () {
    late Uint8List data;
    late String fullSha;

    setUp(() {
      const int totalBytes = 1048586; // 1048576 + 10
      data = Uint8List(totalBytes);
      for (int i = 0; i < data.length; i += 1) {
        data[i] = i % 251;
      }
      fullSha = sha256Hex(data);
    });

    test('新上传：按会话 chunkSize 分块、逐块校验摘要并提交', () async {
      final List<String> log = <String>[];
      int uploaded = 0;
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String path = request.uri.path;
          if (request.method == 'POST' && path == '/v1/host/uploads') {
            log.add('create');
            return jsonResponse(
              _uploadSessionJson(chunkSize: 1048576, totalBytes: data.length),
              statusCode: 201,
            );
          }
          if (request.method == 'PUT') {
            final RegExpMatch match = RegExp(r'/chunks/(\d+)$').firstMatch(path)!;
            final int index = int.parse(match.group(1)!);
            final int length = request.bodyBytes!.length;
            uploaded += length;
            log.add('put:$index:${request.headers['X-Chunk-Sha256']}:$length');
            expect(request.headers['X-Chunk-Sha256'], sha256Hex(request.bodyBytes!));
            return jsonResponse(_chunkResultJson(index, length, uploaded));
          }
          if (request.method == 'POST' && path == '/v1/host/uploads/$_uploadSessionId/complete') {
            log.add('complete');
            return jsonResponse(loadExampleJson('uploadCompleteResult'));
          }
          throw StateError('未预置路由: ${request.method} $path');
        },
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
        idempotencyKeyGenerator: () => '019a0000-0000-7000-8000-0000000000c1',
      );
      final AttachmentUploader uploader = AttachmentUploader(host, retryDelay: Duration.zero);
      final List<String> progress = <String>[];
      final List<String> sessions = <String>[];

      final Result<UploadCompleteResult> result = await uploader.upload(
        filename: 'big.bin',
        mimeType: 'application/octet-stream',
        totalBytes: data.length,
        sha256Hex: fullSha,
        openRange: (int start, int end) => Stream<List<int>>.value(data.sublist(start, end)),
        onProgress: (int uploadedBytes, int totalBytes, int chunkIndex) {
          progress.add('$uploadedBytes/$totalBytes@$chunkIndex');
        },
        onSessionReady: (UploadSession session) {
          sessions.add(session.uploadSessionId);
        },
      );
      expectSuccess(result, 'upload');
      expect((result as ResultSuccess<UploadCompleteResult>).value.attachmentId, _attachmentId);
      expect(sessions, <String>[_uploadSessionId]);
      expect(log, <String>[
        'create',
        'put:0:${sha256Hex(data.sublist(0, 1048576))}:1048576',
        'put:1:${sha256Hex(data.sublist(1048576))}:10',
        'complete',
      ]);
      expect(progress, <String>[
        '1048576/${data.length}@0',
        '${data.length}/${data.length}@1',
      ]);
      expect(transport.requests, hasLength(4));

      // create 的幂等键由生成器提供；complete 同样携带 UUIDv7。
      expect(transport.requests[0].headers['Idempotency-Key'], '019a0000-0000-7000-8000-0000000000c1');
      expect(transport.requests[2].headers.containsKey('Idempotency-Key'), isFalse);
      expect(isUuidV7(transport.requests[3].headers['Idempotency-Key']!), isTrue);

      final Map<String, Object?> completeBody = decodeJsonBody(transport.requests[3]);
      expect(completeBody, <String, Object?>{
        'totalBytes': data.length,
        'sha256Hex': fullSha,
        'filename': 'big.bin',
        'mimeType': 'application/octet-stream',
      });
    });

    test('断点续传：只上传 receivedChunkIndexes 缺失的分块', () async {
      final List<String> log = <String>[];
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String path = request.uri.path;
          if (request.method == 'GET' && path == '/v1/host/uploads/$_uploadSessionId') {
            log.add('get');
            return jsonResponse(
              _uploadSessionJson(
                chunkSize: 1048576,
                totalBytes: data.length,
                uploadedBytes: 1048576,
                receivedChunkIndexes: <int>[0],
              ),
            );
          }
          if (request.method == 'PUT') {
            final int index = int.parse(RegExp(r'/chunks/(\d+)$').firstMatch(path)!.group(1)!);
            log.add('put:$index');
            return jsonResponse(_chunkResultJson(index, request.bodyBytes!.length, data.length));
          }
          if (request.method == 'POST' && path == '/v1/host/uploads/$_uploadSessionId/complete') {
            log.add('complete');
            return jsonResponse(loadExampleJson('uploadCompleteResult'));
          }
          throw StateError('未预置路由: ${request.method} $path');
        },
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      final AttachmentUploader uploader = AttachmentUploader(host, retryDelay: Duration.zero);
      final List<String> progress = <String>[];

      final Result<UploadCompleteResult> result = await uploader.upload(
        filename: 'big.bin',
        mimeType: 'application/octet-stream',
        totalBytes: data.length,
        sha256Hex: fullSha,
        resumeSessionId: _uploadSessionId,
        openRange: (int start, int end) => Stream<List<int>>.value(data.sublist(start, end)),
        onProgress: (int uploadedBytes, int totalBytes, int chunkIndex) {
          progress.add('$chunkIndex:$uploadedBytes');
        },
      );
      expectSuccess(result, 'resume upload');
      expect(log, <String>['get', 'put:1', 'complete']);
      expect(progress, <String>['1:${data.length}']);
      expect(transport.requests[1].bodyBytes, data.sublist(1048576));
    });

    test('空文件：不发送分块直接提交', () async {
      final List<String> log = <String>[];
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String path = request.uri.path;
          if (request.method == 'POST' && path == '/v1/host/uploads') {
            log.add('create');
            return jsonResponse(
              _uploadSessionJson(chunkSize: 1048576, totalBytes: 0),
              statusCode: 201,
            );
          }
          if (request.method == 'POST' && path == '/v1/host/uploads/$_uploadSessionId/complete') {
            log.add('complete');
            return jsonResponse(loadExampleJson('uploadCompleteResult'));
          }
          throw StateError('未预置路由: ${request.method} $path');
        },
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      final AttachmentUploader uploader = AttachmentUploader(host, retryDelay: Duration.zero);
      final Result<UploadCompleteResult> result = await uploader.upload(
        filename: 'empty.bin',
        mimeType: 'application/octet-stream',
        totalBytes: 0,
        sha256Hex: sha256Hex(const <int>[]),
        openRange: (int start, int end) => Stream<List<int>>.value(<int>[]),
      );
      expectSuccess(result, 'empty upload');
      expect(log, <String>['create', 'complete']);
    });

    test('会话状态不可续传时返回对应错误', () async {
      Future<Result<UploadCompleteResult>> uploadWithStatus(String status) {
        final FakeTransport transport = FakeTransport(
          onSend: (_) => jsonResponse(
            _uploadSessionJson(
              status: status,
              chunkSize: 1048576,
              totalBytes: data.length,
            ),
          ),
        );
        final HostDataClient host = HostDataClient(
          uploadUrl: _uploadUrl,
          uploadToken: _uploadToken,
          transport: transport,
        );
        return AttachmentUploader(host, retryDelay: Duration.zero).upload(
          filename: 'big.bin',
          mimeType: 'application/octet-stream',
          totalBytes: data.length,
          sha256Hex: fullSha,
          resumeSessionId: _uploadSessionId,
          openRange: (int start, int end) => Stream<List<int>>.value(data.sublist(start, end)),
        );
      }

      expectFailureCode(await uploadWithStatus('expired'), ContractErrorCodes.expired);
      expectFailureCode(await uploadWithStatus('completed'), ContractErrorCodes.conflict);
      expectFailureCode(await uploadWithStatus('aborted'), ContractErrorCodes.conflict);
      expectFailureCode(await uploadWithStatus('paused'), ContractErrorCodes.invalidResponse);
    });

    test('续传会话 totalBytes 不一致时返回 validation_error', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(
          _uploadSessionJson(chunkSize: 1048576, totalBytes: data.length + 1),
        ),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      final Result<UploadCompleteResult> result =
          await AttachmentUploader(host, retryDelay: Duration.zero).upload(
        filename: 'big.bin',
        mimeType: 'application/octet-stream',
        totalBytes: data.length,
        sha256Hex: fullSha,
        resumeSessionId: _uploadSessionId,
        openRange: (int start, int end) => Stream<List<int>>.value(data.sublist(start, end)),
      );
      expectFailureCode(result, ContractErrorCodes.validationError);
      expect(transport.requests, hasLength(1));
    });

    test('网络错误/503 重试同一分块，403 不重试', () async {
      int putAttempts = 0;
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String path = request.uri.path;
          if (request.method == 'POST' && path == '/v1/host/uploads') {
            return jsonResponse(
              _uploadSessionJson(chunkSize: 1048576, totalBytes: 10),
              statusCode: 201,
            );
          }
          if (request.method == 'PUT') {
            putAttempts += 1;
            if (putAttempts == 1) {
              throw const ApiTransportException(ApiTransportErrorKind.network);
            }
            if (putAttempts == 2) {
              return jsonResponse(_envelope('service_unavailable', 'busy'), statusCode: 503);
            }
            return jsonResponse(_chunkResultJson(0, 10, 10));
          }
          if (request.method == 'POST' && path == '/v1/host/uploads/$_uploadSessionId/complete') {
            return jsonResponse(loadExampleJson('uploadCompleteResult'));
          }
          throw StateError('未预置路由: ${request.method} $path');
        },
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      final Uint8List small = Uint8List.fromList(List<int>.generate(10, (int i) => i));
      final Result<UploadCompleteResult> retried =
          await AttachmentUploader(host, maxChunkAttempts: 3, retryDelay: Duration.zero).upload(
        filename: 'small.bin',
        mimeType: 'application/octet-stream',
        totalBytes: 10,
        sha256Hex: sha256Hex(small),
        openRange: (int start, int end) => Stream<List<int>>.value(small.sublist(start, end)),
      );
      expectSuccess(retried, 'retry upload');
      expect(putAttempts, 3);

      // 403 不重试。
      int forbiddenAttempts = 0;
      final FakeTransport forbiddenTransport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String path = request.uri.path;
          if (request.method == 'POST' && path == '/v1/host/uploads') {
            return jsonResponse(
              _uploadSessionJson(chunkSize: 1048576, totalBytes: 10),
              statusCode: 201,
            );
          }
          if (request.method == 'PUT') {
            forbiddenAttempts += 1;
            return jsonResponse(_envelope('forbidden', 'denied'), statusCode: 403);
          }
          throw StateError('未预置路由: ${request.method} $path');
        },
      );
      final HostDataClient forbiddenHost = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: forbiddenTransport,
      );
      final Result<UploadCompleteResult> forbidden =
          await AttachmentUploader(forbiddenHost, maxChunkAttempts: 3, retryDelay: Duration.zero).upload(
        filename: 'small.bin',
        mimeType: 'application/octet-stream',
        totalBytes: 10,
        sha256Hex: sha256Hex(small),
        openRange: (int start, int end) => Stream<List<int>>.value(small.sublist(start, end)),
      );
      expectFailureCode(forbidden, ContractErrorCodes.forbidden);
      expect(forbiddenAttempts, 1);
    });

    test('数据源长度不足或读取异常返回 io_error 且不提交', () async {
      int puts = 0;
      final FakeTransport transport = FakeTransport(
        onSend: (ApiHttpRequest request) {
          final String path = request.uri.path;
          if (request.method == 'POST' && path == '/v1/host/uploads') {
            return jsonResponse(
              _uploadSessionJson(chunkSize: 1048576, totalBytes: 10),
              statusCode: 201,
            );
          }
          if (request.method == 'PUT') {
            puts += 1;
          }
          throw StateError('未预置路由: ${request.method} $path');
        },
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      final AttachmentUploader uploader = AttachmentUploader(host, retryDelay: Duration.zero);

      final Result<UploadCompleteResult> short = await uploader.upload(
        filename: 'short.bin',
        mimeType: 'application/octet-stream',
        totalBytes: 10,
        sha256Hex: sha256Hex(const <int>[1, 2, 3, 4, 5]),
        openRange: (int start, int end) => Stream<List<int>>.value(<int>[1, 2, 3]),
      );
      expectFailureCode(short, ContractErrorCodes.ioError);
      expect(puts, 0);

      final Result<UploadCompleteResult> broken = await uploader.upload(
        filename: 'broken.bin',
        mimeType: 'application/octet-stream',
        totalBytes: 10,
        sha256Hex: sha256Hex(const <int>[1, 2, 3, 4, 5]),
        openRange: (int start, int end) =>
            Stream<List<int>>.error(Exception('disk read failed')),
      );
      expectFailureCode(broken, ContractErrorCodes.ioError);
      expect(puts, 0);
    });

    test('参数校验与分块上限', () async {
      final FakeTransport transport = FakeTransport(onSend: (_) => jsonResponse(null));
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      expect(
        () => AttachmentUploader(host, maxChunkAttempts: 0),
        throwsArgumentError,
      );
      final AttachmentUploader uploader = AttachmentUploader(host, retryDelay: Duration.zero);

      expectFailureCode(
        await uploader.upload(
          filename: '',
          mimeType: 'application/octet-stream',
          totalBytes: 1,
          sha256Hex: _sha,
          openRange: (int start, int end) => Stream<List<int>>.value(<int>[1]),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await uploader.upload(
          filename: 'a.bin',
          mimeType: 'not mime',
          totalBytes: 1,
          sha256Hex: _sha,
          openRange: (int start, int end) => Stream<List<int>>.value(<int>[1]),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await uploader.upload(
          filename: 'a.bin',
          mimeType: 'application/octet-stream',
          totalBytes: 5000000001,
          sha256Hex: _sha,
          openRange: (int start, int end) => Stream<List<int>>.value(<int>[1]),
        ),
        ContractErrorCodes.validationError,
      );
      expectFailureCode(
        await uploader.upload(
          filename: 'a.bin',
          mimeType: 'application/octet-stream',
          totalBytes: 1,
          sha256Hex: 'not-sha',
          openRange: (int start, int end) => Stream<List<int>>.value(<int>[1]),
        ),
        ContractErrorCodes.validationError,
      );
      expect(transport.requests, isEmpty);
    });

    test('服务端返回非法 chunkSize 或分块数超限时拒绝上传', () async {
      final FakeTransport transport = FakeTransport(
        onSend: (_) => jsonResponse(
          _uploadSessionJson(chunkSize: 1000, totalBytes: 10),
          statusCode: 201,
        ),
      );
      final HostDataClient host = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: transport,
      );
      final AttachmentUploader uploader = AttachmentUploader(host, retryDelay: Duration.zero);
      final Result<UploadCompleteResult> invalidChunkSize = await uploader.upload(
        filename: 'a.bin',
        mimeType: 'application/octet-stream',
        totalBytes: 10,
        sha256Hex: _sha,
        openRange: (int start, int end) => Stream<List<int>>.value(<int>[1]),
      );
      expectFailureCode(invalidChunkSize, ContractErrorCodes.invalidResponse);

      // 597 块上限：chunkSize = 1 MiB 时最大 597 块 = 626,000,000 字节以内；
      // 超过上限的声明大小在创建会话前即被本地拦截（5 GB 上限以内但块数超限）。
      final FakeTransport manyChunks = FakeTransport(
        onSend: (_) => jsonResponse(
          _uploadSessionJson(chunkSize: 1048576, totalBytes: 597 * 1048576 + 1),
          statusCode: 201,
        ),
      );
      final HostDataClient manyHost = HostDataClient(
        uploadUrl: _uploadUrl,
        uploadToken: _uploadToken,
        transport: manyChunks,
      );
      final Result<UploadCompleteResult> tooMany = await AttachmentUploader(manyHost).upload(
        filename: 'a.bin',
        mimeType: 'application/octet-stream',
        totalBytes: 597 * 1048576 + 1,
        sha256Hex: _sha,
        openRange: (int start, int end) => const Stream<List<int>>.empty(),
      );
      expectFailureCode(tooMany, ContractErrorCodes.validationError);
    });
  });
}
