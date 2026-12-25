/// 附件上传/下载/删除控制器。
///
/// 上传链路：`AttachmentsApi.authorizeUpload` → `HostDataClient.fromAuthorization`
/// → `AttachmentUploader.upload`（流式分块，不把整文件读入内存）。
/// 下载/删除链路：`AttachmentsApi.getAttachmentAccess`（读取元数据、下载令牌
/// 与 `X-Attachment-Delete-Token`）→ `HostDataClient` 直连服主主机。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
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
  AttachmentController(super.session, {ApiTransport? transport})
      : _transport = transport;

  final ApiTransport? _transport;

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
        const ApiFailure(code: ContractErrorCodes.ioError, message: '文件不存在或无法访问'),
      );
      return null;
    }
    final int length = await file.length();
    if (length > Contract.maxAttachmentBytes) {
      applyActionFailure(
        const ApiFailure(
          code: ContractErrorCodes.validationError,
          message: '文件超过 5 GB 上限',
        ),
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
      applyActionFailure((authorization as ResultFailure<UploadAuthorization>).error);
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
    final String? hostUploadsUrl =
        downloadUrl == null ? null : deriveHostUploadsUrl(downloadUrl, attachmentId);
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
    final String? hostUploadsUrl =
        downloadUrl == null ? null : deriveHostUploadsUrl(downloadUrl, attachmentId);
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

  static Future<Uint8List> _readLimited(Stream<List<int>> stream, int limit) async {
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
