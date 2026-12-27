/// 附件上传/下载/删除控制器。
///
/// 上传链路：`AttachmentsApi.authorizeUpload` → `HostDataClient.fromAuthorization`
/// → `AttachmentUploader.upload`（流式分块，不把整文件读入内存）。
/// 下载/删除链路：`AttachmentsApi.getAttachmentAccess`（读取元数据、下载令牌
/// 与 `X-Attachment-Delete-Token`）→ `HostDataClient` 直连服主主机。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/chat/attachment_policy.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/async_controller.dart';

/// 常见扩展名到 MIME 的最小映射；未知扩展名回退为二进制流。
String guessMimeType(String filename) {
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
    case 'json':
      return 'application/json';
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

/// 由附件下载地址（`.../v1/host/attachments/{attachmentId}`）推导同一主机的
/// 上传端点（`.../v1/host/uploads`），供 `HostDataClient` 解析主机源使用。
///
/// 不匹配该契约形状时返回 null：界面据此显示明确错误，而不是伪造下载成功。
String? deriveHostUploadsUrl(String downloadUrl, String attachmentId) {
  final Uri? uri = Uri.tryParse(downloadUrl);
  if (uri == null || uri.host.isEmpty) {
    return null;
  }
  const String attachmentsSegment = '/v1/host/attachments/';
  final int index = uri.path.indexOf(attachmentsSegment);
  if (index < 0) {
    return null;
  }
  final String suffix = uri.path.substring(index + attachmentsSegment.length);
  if (suffix != attachmentId) {
    return null;
  }
  final String prefix = uri.path.substring(0, index);
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: '$prefix/v1/host/uploads',
  ).toString();
}

/// 清理服务端文件名中的路径分隔符与非法字符，避免写出目标目录。
String safeAttachmentFilename(String filename) {
  final String base = filename.replaceAll('\\', '/').split('/').last;
  final String cleaned =
      base.replaceAll(RegExp(r'[\x00-\x1F<>:"|?*]'), '_').trim();
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
    return 'attachment';
  }
  return cleaned;
}

/// 同名文件已存在时追加 ` (1)`、` (2)`，不覆盖用户已有文件。
File uniqueDownloadTarget(Directory directory, String filename) {
  final String separator = Platform.pathSeparator;
  final int dot = filename.lastIndexOf('.');
  final String base = dot > 0 ? filename.substring(0, dot) : filename;
  final String extension = dot > 0 ? filename.substring(dot) : '';
  File candidate = File('${directory.path}$separator$filename');
  int counter = 1;
  while (candidate.existsSync()) {
    candidate = File(
      '${directory.path}$separator$base ($counter)$extension',
    );
    counter += 1;
  }
  return candidate;
}

/// 从附件下载地址中提取控制平面签发的短期下载令牌（`download_token` 查询参数）。
///
/// 令牌由 Worker 在返回 `Attachment.downloadUrl` 时嵌入，主机数据面以
/// `Authorization: Bearer <token>` 校验；缺失或为空时返回 null，由调用方决定
/// 是否回退到会话令牌。
String? extractDownloadToken(String downloadUrl) {
  final Uri? uri = Uri.tryParse(downloadUrl);
  if (uri == null) {
    return null;
  }
  final String? token;
  try {
    token = uri.queryParameters['download_token'];
  } on FormatException {
    return null;
  }
  if (token == null || token.isEmpty) {
    return null;
  }
  return token;
}

class AttachmentController extends AsyncController {
  AttachmentController(
    super.session, {
    ApiTransport? transport,
    Future<Directory> Function()? downloadDirectoryProvider,
  })  : _transport = transport,
        _downloadDirectoryProvider =
            downloadDirectoryProvider ?? _defaultDownloadDirectory;

  final ApiTransport? _transport;
  final Future<Directory> Function() _downloadDirectoryProvider;

  static Future<Directory> _defaultDownloadDirectory() async {
    try {
      final Directory? downloads = await getDownloadsDirectory();
      if (downloads != null) {
        return Directory(
          '${downloads.path}${Platform.pathSeparator}ZFVoice',
        );
      }
    } catch (_) {
      // Android 等平台可能不支持系统下载目录，回退应用文档目录。
    }
    final Directory documents = await getApplicationDocumentsDirectory();
    return Directory(
      '${documents.path}${Platform.pathSeparator}ZFVoice Downloads',
    );
  }

  int _uploadedBytes = 0;
  int _totalBytes = 0;

  /// 上传进度（字节）。
  int get uploadedBytes => _uploadedBytes;
  int get totalBytes => _totalBytes;

  double get progress =>
      _totalBytes <= 0 ? 0 : (_uploadedBytes / _totalBytes).clamp(0.0, 1.0);

  String? _lastAttachmentId;

  /// 最近一次成功上传得到的附件 ID。
  String? get lastAttachmentId => _lastAttachmentId;

  String? _lastFilename;
  String? get lastFilename => _lastFilename;

  bool _downloading = false;
  int _downloadedBytes = 0;
  int _downloadTotalBytes = 0;
  String? _lastDownloadPath;

  bool _cancelDownloadRequested = false;
  bool _lastDownloadCancelled = false;
  DateTime? _downloadStartedAt;
  int _downloadBaseBytes = 0;
  double? _downloadBytesPerSecond;

  bool get downloading => _downloading;
  int get downloadedBytes => _downloadedBytes;
  int get downloadTotalBytes => _downloadTotalBytes;
  double get downloadProgress => _downloadTotalBytes <= 0
      ? 0
      : (_downloadedBytes / _downloadTotalBytes).clamp(0.0, 1.0);

  /// 已请求取消当前下载；界面据此把按钮置为“取消中…”。
  bool get downloadCancelRequested => _cancelDownloadRequested;

  /// 最近一次下载是否被用户取消（`.part` 已保留，可续传）。
  bool get lastDownloadCancelled => _lastDownloadCancelled;

  /// 当前平均下载速率（字节/秒）；不足 0.5 秒或尚未收到数据时为 null。
  double? get downloadBytesPerSecond => _downloadBytesPerSecond;

  /// 预计剩余时间；缺少速率信息时为 null。
  Duration? get downloadEta {
    final double? speed = _downloadBytesPerSecond;
    if (speed == null || speed <= 0) {
      return null;
    }
    final int remaining = _downloadTotalBytes - _downloadedBytes;
    if (remaining <= 0) {
      return null;
    }
    return Duration(milliseconds: (remaining / speed * 1000).round());
  }

  /// 请求取消当前下载：保留 `.part` 文件，下次下载同一附件时续传。
  ///
  /// 传输循环在下一个数据块检查标志位；未在下载时调用无副作用。
  void cancelDownload() {
    if (!_downloading || _cancelDownloadRequested) {
      return;
    }
    _cancelDownloadRequested = true;
    notifyListeners();
  }

  /// 最近一次成功下载落盘的绝对路径。
  String? get lastDownloadPath => _lastDownloadPath;

  /// 下载预览：仅读取前若干字节，避免整文件入内存。
  static const int previewBytes = 1024;

  int? _previewLength;
  String? _previewContentType;
  bool _previewPartial = false;

  int? get previewLength => _previewLength;
  String? get previewContentType => _previewContentType;
  bool get previewPartial => _previewPartial;

  String? _lastDeletedAttachmentId;

  /// 最近一次成功删除的附件 ID。
  String? get lastDeletedAttachmentId => _lastDeletedAttachmentId;

  /// 上传本地文件；成功返回附件 ID，失败返回 null（错误写入状态）。
  ///
  /// 当前不支持中途取消：界面不提供取消按钮，避免出现无效控件。
  Future<String?> upload({
    required String channelId,
    required String filePath,
  }) async {
    final File file = File(filePath);
    if (!file.existsSync()) {
      applyActionFailure(
        const ApiFailure(
            code: ContractErrorCodes.ioError, message: '文件不存在或无法访问'),
      );
      return null;
    }
    final int length = await file.length();
    // B-4：聊天附件维持 8 MiB 本地拦截（与站点一致）。下面的流式分块上传链路
    // （AttachmentUploader / HostDataClient）为旧的大文件通道，代码与测试保留，
    // 但当前客户端不暴露任何入口；恢复入口时再放开上限即可。
    final String? reject = AttachmentPolicy.rejectionReason(length);
    if (reject != null) {
      applyActionFailure(
        ApiFailure(code: ContractErrorCodes.validationError, message: reject),
      );
      return null;
    }

    beginAction();
    _uploadedBytes = 0;
    _totalBytes = length;
    notifyListeners();

    final String filename = file.uri.pathSegments.isEmpty
        ? 'attachment'
        : file.uri.pathSegments.last;
    final String mimeType = guessMimeType(filename);

    String sha256Hex;
    try {
      sha256Hex = await sha256HexOfStream(file.openRead());
    } on FileSystemException {
      applyActionFailure(
        const ApiFailure(code: ContractErrorCodes.ioError, message: '读取文件失败'),
      );
      return null;
    }

    final Result<UploadAuthorization> authorization =
        await session.client.attachments.authorizeUpload(
      channelId,
      UploadAuthorizationRequest(
        filename: filename,
        mimeType: mimeType,
        sizeBytes: length,
        sha256Hex: sha256Hex,
      ),
    );
    final UploadAuthorization? auth = authorization.valueOrNull;
    if (auth == null) {
      applyActionFailure(
          (authorization as ResultFailure<UploadAuthorization>).error);
      return null;
    }

    HostDataClient? host;
    try {
      host = HostDataClient.fromAuthorization(
        auth,
        attachmentToken: () => session.session?.sessionToken,
        transport: _transport,
      );
    } on ArgumentError {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.invalidResponse,
          message: '上传授权中的 uploadUrl 不符合契约',
        ),
      );
      return null;
    }

    try {
      final AttachmentUploader uploader = AttachmentUploader(host);
      final Result<UploadCompleteResult> result = await uploader.upload(
        filename: filename,
        mimeType: mimeType,
        totalBytes: length,
        sha256Hex: sha256Hex,
        openRange: (int start, int endExclusive) =>
            file.openRead(start, endExclusive),
        onProgress: (int uploaded, int total, int _) {
          _uploadedBytes = uploaded;
          _totalBytes = total;
          notifyListeners();
        },
      );
      String? attachmentId;
      result.when(
        success: (UploadCompleteResult value) {
          attachmentId = value.attachmentId;
          _lastAttachmentId = value.attachmentId;
          _lastFilename = value.filename;
          _uploadedBytes = value.sizeBytes;
          endAction();
        },
        failure: applyActionFailure,
      );
      return attachmentId;
    } finally {
      host.close();
    }
  }

  /// 用单 Range 预览附件前 [previewBytes] 字节。
  ///
  /// 凭据优先使用 `Attachment.downloadUrl` 中由 Worker 签发的
  /// `download_token`（主机数据面本地验签）；地址未携带令牌时回退会话令牌。
  /// 服务端拒绝时如实显示错误，不伪造成功。
  Future<bool> preview(String attachmentId) async {
    beginAction();
    final Result<Attachment> meta =
        await session.client.attachments.getAttachment(attachmentId);
    final Attachment? attachment = meta.valueOrNull;
    if (attachment == null) {
      applyActionFailure((meta as ResultFailure<Attachment>).error);
      return false;
    }
    final String? downloadUrl = attachment.downloadUrl;
    final String? hostUploadsUrl = downloadUrl == null
        ? null
        : deriveHostUploadsUrl(downloadUrl, attachmentId);
    if (hostUploadsUrl == null) {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.forbidden,
          message: '附件下载地址缺失或不符合主机数据面契约',
        ),
      );
      return false;
    }
    final String? downloadToken =
        downloadUrl == null ? null : extractDownloadToken(downloadUrl);

    HostDataClient? host;
    try {
      host = HostDataClient(
        uploadUrl: hostUploadsUrl,
        // 仅使用下载端点；上传端点不会由此客户端调用。
        uploadToken: '',
        attachmentToken: () => downloadToken ?? session.session?.sessionToken,
        transport: _transport,
      );
    } on ArgumentError {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.invalidResponse,
          message: '附件下载地址不是合法的 https 主机数据面地址',
        ),
      );
      return false;
    }

    try {
      final Result<DownloadResponse> result = await host.downloadAttachment(
        attachmentId,
        range: const HttpByteRange(start: 0, end: previewBytes - 1),
      );
      final DownloadResponse? response = result.valueOrNull;
      if (response == null) {
        applyActionFailure((result as ResultFailure<DownloadResponse>).error);
        return false;
      }
      final Uint8List bytes = await _readLimited(response.body, previewBytes);
      await response.cancel();
      _previewLength = bytes.length;
      _previewContentType = response.contentType;
      _previewPartial = response.isPartial;
      endAction();
      return true;
    } finally {
      host.close();
    }
  }

  /// 下载附件并流式写入本地文件；支持从 `.part` 断点续传与 SHA-256 校验。
  ///
  /// 默认保存到系统下载目录下的 `ZFVoice` 子目录；平台不提供下载目录时
  /// 回退应用文档目录。同名文件自动追加序号，不覆盖已有文件。
  Future<String?> download(String attachmentId) async {
    final Result<Attachment> meta =
        await session.client.attachments.getAttachment(attachmentId);
    final Attachment? attachment = meta.valueOrNull;
    if (attachment == null) {
      applyActionFailure((meta as ResultFailure<Attachment>).error);
      return null;
    }
    final String? downloadUrl = attachment.downloadUrl;
    final String? hostUploadsUrl = downloadUrl == null
        ? null
        : deriveHostUploadsUrl(downloadUrl, attachmentId);
    if (hostUploadsUrl == null) {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.forbidden,
          message: '附件下载地址缺失或不符合主机数据面契约',
        ),
      );
      return null;
    }
    final String? downloadToken =
        downloadUrl == null ? null : extractDownloadToken(downloadUrl);

    beginAction();
    _downloading = true;
    _downloadedBytes = 0;
    _downloadTotalBytes = attachment.sizeBytes;
    _cancelDownloadRequested = false;
    _lastDownloadCancelled = false;
    _downloadBytesPerSecond = null;
    _downloadStartedAt = null;
    _downloadBaseBytes = 0;
    notifyListeners();

    HostDataClient? host;
    IOSink? sink;
    DownloadResponse? response;
    File? part;
    try {
      host = HostDataClient(
        uploadUrl: hostUploadsUrl,
        uploadToken: '',
        attachmentToken: () => downloadToken ?? session.session?.sessionToken,
        transport: _transport,
      );
      final Directory directory = await _downloadDirectoryProvider();
      await directory.create(recursive: true);
      File target = uniqueDownloadTarget(
        directory,
        safeAttachmentFilename(attachment.filename),
      );
      part = File('${target.path}.part');

      int offset = await part.exists() ? await part.length() : 0;
      if (offset > attachment.sizeBytes) {
        await part.delete();
        offset = 0;
      }
      if (offset > 0 && offset == attachment.sizeBytes) {
        final String hash = await sha256HexOfStream(part.openRead());
        if (hash.toLowerCase() == attachment.sha256Hex.toLowerCase()) {
          if (await target.exists()) {
            target = uniqueDownloadTarget(
              directory,
              target.path.split(Platform.pathSeparator).last,
            );
          }
          await part.rename(target.path);
          _lastDownloadPath = target.path;
          _downloadedBytes = attachment.sizeBytes;
          endAction();
          return target.path;
        }
        await part.delete();
        offset = 0;
      }
      _downloadedBytes = offset;
      notifyListeners();

      final Result<DownloadResponse> result = await host.downloadAttachment(
        attachmentId,
        range: offset > 0 ? HttpByteRange.fromOffset(offset) : null,
      );
      response = result.valueOrNull;
      if (response == null) {
        applyActionFailure(
          (result as ResultFailure<DownloadResponse>).error,
        );
        return null;
      }
      if (offset > 0 && response.isPartial) {
        final RegExpMatch? range = RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$')
            .firstMatch(response.contentRange ?? '');
        if (range == null || int.parse(range.group(1)!) != offset) {
          applyActionFailure(
            const ApiFailure(
              code: ContractErrorCodes.invalidResponse,
              message: '主机返回的 Range 起点与续传位置不一致',
            ),
          );
          return null;
        }
      }

      final bool append = offset > 0 && response.isPartial;
      if (!append) {
        offset = 0;
      }
      _downloadedBytes = offset;
      _downloadBaseBytes = offset;
      _downloadStartedAt = DateTime.now();
      notifyListeners();

      sink = part.openWrite(
        mode: append ? FileMode.append : FileMode.write,
      );
      await for (final List<int> chunk in response.body) {
        if (_cancelDownloadRequested) {
          break;
        }
        sink.add(chunk);
        offset += chunk.length;
        _downloadedBytes = offset;
        _updateDownloadSpeed(offset);
        notifyListeners();
      }
      await sink.flush();
      await sink.close();
      sink = null;

      if (_cancelDownloadRequested) {
        // 保留 `.part`：下次下载同一附件时从断点继续。
        _lastDownloadCancelled = true;
        _downloadBytesPerSecond = null;
        endAction();
        return null;
      }

      final int actualSize = await part.length();
      if (actualSize != attachment.sizeBytes) {
        applyActionFailure(
          ApiFailure(
            code: ContractErrorCodes.ioError,
            message: '下载不完整：期望 ${attachment.sizeBytes} 字节，实际 $actualSize 字节',
          ),
        );
        return null;
      }
      final String actualHash = await sha256HexOfStream(part.openRead());
      if (actualHash.toLowerCase() != attachment.sha256Hex.toLowerCase()) {
        await part.delete();
        applyActionFailure(
          const ApiFailure(
            code: ContractErrorCodes.ioError,
            message: '附件 SHA-256 校验失败，已删除临时文件',
          ),
        );
        return null;
      }
      if (await target.exists()) {
        target = uniqueDownloadTarget(
          directory,
          target.path.split(Platform.pathSeparator).last,
        );
      }
      await part.rename(target.path);
      _lastDownloadPath = target.path;
      _downloadedBytes = attachment.sizeBytes;
      endAction();
      return target.path;
    } on FileSystemException {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.ioError,
          message: '写入下载文件失败，请检查磁盘空间与目录权限',
        ),
      );
      return null;
    } catch (_) {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.ioError,
          message: '下载失败，请检查网络后重试',
        ),
      );
      return null;
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {
          // 关闭失败已由上面的错误路径覆盖。
        }
      }
      try {
        await response?.cancel();
      } catch (_) {
        // 正文已消费完毕时取消可能失败，不影响结果。
      }
      host?.close();
      _downloading = false;
      notifyListeners();
    }
  }

  /// 删除附件：控制平面元数据响应头 `X-Attachment-Delete-Token` 给出短期删除
  /// 令牌（仅上传者或服务器 `owner`/`admin`），再以 `Authorization: Bearer`
  /// 直连主机数据面 `DELETE /v1/host/attachments/{attachmentId}`。
  ///
  /// 成功返回 true 并清空本地预览状态；无删除令牌（非上传者/非管理员）、
  /// 响应头畸形或主机拒绝时如实失败，不伪造成功。
  Future<bool> delete(String attachmentId) async {
    beginAction();
    final Result<AttachmentAccess> meta =
        await session.client.attachments.getAttachmentAccess(attachmentId);
    final AttachmentAccess? access = meta.valueOrNull;
    if (access == null) {
      applyActionFailure((meta as ResultFailure<AttachmentAccess>).error);
      return false;
    }
    final String? downloadUrl = access.attachment.downloadUrl;
    final String? hostUploadsUrl = downloadUrl == null
        ? null
        : deriveHostUploadsUrl(downloadUrl, attachmentId);
    if (hostUploadsUrl == null) {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.forbidden,
          message: '附件下载地址缺失或不符合主机数据面契约',
        ),
      );
      return false;
    }
    final String? deleteToken = access.deleteToken;
    if (deleteToken == null) {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.forbidden,
          message: '当前账号无权删除该附件（仅上传者或服务器管理员可删除）',
        ),
      );
      return false;
    }

    HostDataClient? host;
    try {
      host = HostDataClient(
        uploadUrl: hostUploadsUrl,
        // 仅使用删除端点；上传端点不会由此客户端调用。
        uploadToken: '',
        attachmentToken: () => session.session?.sessionToken,
        transport: _transport,
      );
    } on ArgumentError {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.invalidResponse,
          message: '附件下载地址不是合法的 https 主机数据面地址',
        ),
      );
      return false;
    }

    try {
      final Result<void> result =
          await host.deleteAttachment(attachmentId, deleteToken: deleteToken);
      return result.when(
        success: (_) {
          _lastDeletedAttachmentId = attachmentId;
          _previewLength = null;
          _previewContentType = null;
          _previewPartial = false;
          endAction();
          return true;
        },
        failure: (AppError error) {
          applyActionFailure(error);
          return false;
        },
      );
    } finally {
      host.close();
    }
  }

  /// 依据已接收字节与起始时间估算平均速率（不足 0.5 秒不估算）。
  void _updateDownloadSpeed(int bytes) {
    final DateTime? started = _downloadStartedAt;
    if (started == null) {
      return;
    }
    final double seconds =
        DateTime.now().difference(started).inMilliseconds / 1000.0;
    if (seconds < 0.5) {
      return;
    }
    final int delta = bytes - _downloadBaseBytes;
    if (delta <= 0) {
      return;
    }
    _downloadBytesPerSecond = delta / seconds;
  }

  static Future<Uint8List> _readLimited(
      Stream<List<int>> stream, int limit) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    await for (final List<int> chunk in stream) {
      if (builder.length + chunk.length > limit) {
        final int remaining = limit - builder.length;
        if (remaining > 0) {
          builder.add(chunk.sublist(0, remaining));
        }
        break;
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }
}
