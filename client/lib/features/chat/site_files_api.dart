/// 站点房间附件接口（AC-15）：对齐站点 `/api/voice/files` 契约。
///
/// - 上传：`POST /api/voice/files`（multipart：`file` + `channelId`），Bearer 鉴权；
///   8 MiB 上限在客户端本地拦截，超限不发请求。
/// - 下载：`GET /api/voice/files/<id>`，Bearer；支持 Range 断点续传（`.part` 续传、
///   进度回调、可取消）。服务端返回的附件 URL 永远由附件 ID 拼出。
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../../core/errors.dart';
import 'attachment_policy.dart';
import 'chat_models.dart';

/// 下载 / 上传取消令牌：取消后保留 `.part`，下次可断点续传。
class CancelToken {
  bool cancelled = false;
  void cancel() => cancelled = true;
}

String _guessMime(String filename) {
  final int dot = filename.lastIndexOf('.');
  final String ext = dot < 0 ? '' : filename.substring(dot + 1).toLowerCase();
  switch (ext) {
    case 'png':
      return 'image/png';
    case 'jpg':
    case 'jpeg':
      return 'image/jpeg';
    case 'gif':
      return 'image/gif';
    case 'webp':
      return 'image/webp';
    case 'pdf':
      return 'application/pdf';
    case 'txt':
      return 'text/plain';
    case 'mp4':
      return 'video/mp4';
    case 'mp3':
      return 'audio/mpeg';
    case 'zip':
      return 'application/zip';
    default:
      return 'application/octet-stream';
  }
}

String _safeName(String filename) {
  final String base = filename.replaceAll('\\', '/').split('/').last;
  final String cleaned = base.replaceAll(RegExp(r'[\x00-\x1F<>:"|?*]'), '_').trim();
  return cleaned.isEmpty ? 'attachment' : cleaned;
}

class SiteFilesApi {
  SiteFilesApi({
    required this.siteBaseUrl,
    http.Client? client,
    Future<Directory> Function()? directoryProvider,
  })  : _client = client ?? http.Client(),
        _directoryProvider = directoryProvider ?? getApplicationDocumentsDirectory;

  final String siteBaseUrl;
  final http.Client _client;
  final Future<Directory> Function() _directoryProvider;

  /// 上传附件；本地 8 MiB 拦截，超限直接抛中文错误，不发起请求。
  Future<ChatAttachment> upload({
    required String token,
    required String channelId,
    required File file,
    CancelToken? cancel,
    void Function(int sent, int total)? onProgress,
  }) async {
    final int length = await file.length();
    final String? reject = AttachmentPolicy.rejectionReason(length);
    if (reject != null) {
      throw ApiFailure(code: 'attachment_too_large', message: reject);
    }
    if (cancel?.cancelled ?? false) {
      throw const ApiFailure(code: 'cancelled', message: '已取消');
    }

    final http.MultipartRequest request = http.MultipartRequest(
      'POST',
      Uri.parse('$siteBaseUrl/api/voice/files'),
    )
      ..headers['Authorization'] = 'Bearer $token'
      ..fields['channelId'] = channelId
      ..files.add(await http.MultipartFile.fromPath(
        'file',
        file.path,
        filename: _safeName(file.uri.pathSegments.last),
        contentType: null,
      ));

    onProgress?.call(0, length);
    final http.StreamedResponse streamed = await request.send();
    final http.Response response = await http.Response.fromStream(streamed);
    onProgress?.call(length, length);

    if (response.statusCode == 401) {
      throw const ApiFailure(code: 'unauthorized', message: '登录已失效，请重新登录');
    }
    if (response.statusCode >= 400) {
      throw ApiFailure.fromHttpStatus(
        response.statusCode,
        message: _extractError(response),
      );
    }

    final Object? decoded = _tryDecode(response);
    final Object? fileRaw = decoded is Map ? decoded['file'] : null;
    if (fileRaw is! Map<String, Object?>) {
      throw const ApiFailure(code: 'protocol', message: '附件上传响应格式有误');
    }
    return ChatAttachment(
      id: fileRaw['id']?.toString() ?? '',
      name: fileRaw['name']?.toString() ?? '附件',
      size: fileRaw['size'] is int ? fileRaw['size'] as int : length,
      type: fileRaw['type']?.toString() ?? _guessMime(_safeName(file.path)),
      url: fileRaw['url']?.toString(),
    );
  }

  /// 下载附件到应用目录；支持 Range 断点续传，返回最终文件。
  Future<File> download({
    required String token,
    required ChatAttachment attachment,
    CancelToken? cancel,
    void Function(int received, int total)? onProgress,
  }) async {
    final Directory base = await _directoryProvider();
    final Directory dir = Directory('${base.path}${Platform.pathSeparator}attachments');
    if (!await dir.exists()) await dir.create(recursive: true);

    final String name = _safeName(attachment.name);
    final File part = File('${dir.path}${Platform.pathSeparator}${attachment.id}.part');
    final File target = _uniqueTarget(dir, name);

    int existing = 0;
    if (await part.exists()) existing = await part.length();

    final HttpClient httpClient = HttpClient();
    try {
      final Uri uri = Uri.parse('$siteBaseUrl${attachment.downloadPath}');
      final HttpClientRequest req = await httpClient.getUrl(uri);
      req.headers.set('Authorization', 'Bearer $token');
      if (existing > 0) req.headers.set('Range', 'bytes=$existing-');

      final HttpClientResponse res = await req.close();
      final bool rangeOk = res.statusCode == HttpStatus.partialContent;
      if (!rangeOk) {
        // 服务端不支持续传：丢弃已有部分从头写。
        existing = 0;
        if (await part.exists()) await part.delete();
      }

      final contentLength = res.headers.contentLength;
      final int total = existing + contentLength;
      int received = existing;
      onProgress?.call(received, total);

      final IOSink sink = part.openWrite(mode: FileMode.append);
      try {
        await for (final List<int> chunk in res) {
          if (cancel?.cancelled ?? false) {
            await sink.flush();
            await sink.close();
            throw const ApiFailure(code: 'cancelled', message: '已取消');
          }
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      await part.rename(target.path);
      return target;
    } finally {
      httpClient.close(force: true);
    }
  }

  File _uniqueTarget(Directory dir, String filename) {
    final String separator = Platform.pathSeparator;
    final int dot = filename.lastIndexOf('.');
    final String base = dot > 0 ? filename.substring(0, dot) : filename;
    final String extension = dot > 0 ? filename.substring(dot) : '';
    File candidate = File('${dir.path}$separator$filename');
    int counter = 1;
    while (candidate.existsSync()) {
      candidate = File('${dir.path}$separator$base ($counter)$extension');
      counter += 1;
    }
    return candidate;
  }

  String? _extractError(http.Response response) {
    final Object? decoded = _tryDecode(response);
    if (decoded is Map<String, Object?>) {
      final Object? error = decoded['error'] ?? decoded['message'];
      if (error is String && error.isNotEmpty) return error;
    }
    return null;
  }

  Object? _tryDecode(http.Response response) {
    try {
      return jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
    } on FormatException {
      return null;
    }
  }

  void close() => _client.close();
}
