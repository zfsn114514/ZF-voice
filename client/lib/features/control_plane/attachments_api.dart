/// 附件元数据与上传授权 API（`docs/contracts/paths/uploads.yaml` 控制平面部分，2 个端点）。
///
/// 附件字节不经过控制平面：取得 [UploadAuthorization] 后由 `HostDataClient`
/// 直连服主主机 `/v1/host/*` 上传/下载。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';

/// 删除令牌最大长度（与 Worker / Go 主机数据面对令牌长度上限一致）。
const int maxAttachmentDeleteTokenLength = 4096;

/// `GET /v1/attachments/{attachmentId}` 的完整结果：契约内的附件元数据，
/// 以及响应头 `X-Attachment-Delete-Token` 下发的短期删除令牌（可选）。
///
/// 删除令牌由本仓库 Worker 与 Go 主机共享密钥签发，仅上传者或服务器
/// `owner`/`admin` 会收到；它不属于冻结契约的响应体，因此不放入 [Attachment]。
class AttachmentAccess {
  const AttachmentAccess({required this.attachment, this.deleteToken});

  final Attachment attachment;

  /// 仅当调用者是上传者或服务器 `owner`/`admin` 时非空。
  final String? deleteToken;

  /// 当前账号是否有资格删除该附件（由控制平面签发删除令牌决定）。
  bool get canDelete => deleteToken != null;
}

/// 从响应头中提取 `X-Attachment-Delete-Token`（头部名大小写不敏感）。
///
/// 缺失、为空、超过 [maxAttachmentDeleteTokenLength] 或包含空白/控制字符时
/// 返回 null（按无删除权限 fail closed，绝不把畸形值放进请求头）。
String? parseAttachmentDeleteToken(Map<String, String> headers) {
  String? raw;
  headers.forEach((String name, String value) {
    if (name.toLowerCase() == ContractHeaders.attachmentDeleteToken.toLowerCase()) {
      raw = value;
    }
  });
  if (raw == null) {
    return null;
  }
  final String token = raw!.trim();
  if (token.isEmpty || token.length > maxAttachmentDeleteTokenLength) {
    return null;
  }
  for (int i = 0; i < token.length; i += 1) {
    final int code = token.codeUnitAt(i);
    if (code <= 0x20 || code == 0x7f) {
      return null;
    }
  }
  return token;
}

class AttachmentsApi {
  AttachmentsApi(this._call);

  final ApiCaller _call;

  /// `POST /v1/channels/{channelId}/attachments/upload-authorization`：申请短期单用途上传授权。
  Future<Result<UploadAuthorization>> authorizeUpload(
    String channelId,
    UploadAuthorizationRequest request, {
    String? idempotencyKey,
  }) {
    return _call<UploadAuthorization>(
      () {
        final String id = requireUuid(channelId, 'channelId');
        requireLength(request.filename, 'filename', min: 1, max: Contract.maxFileNameLength);
        requireMimeType(request.mimeType, 'mimeType');
        _requireAttachmentSize(request.sizeBytes, 'sizeBytes');
        requireSha256Hex(request.sha256Hex, 'sha256Hex');
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/channels/$id/attachments/upload-authorization',
          body: request.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => UploadAuthorization.fromJson(raw, path: 'uploadAuthorization'),
    );
  }

  /// `GET /v1/attachments/{attachmentId}`：读取附件元数据（不含 `storageKey`）。
  Future<Result<Attachment>> getAttachment(String attachmentId) async {
    final Result<AttachmentAccess> access = await getAttachmentAccess(attachmentId);
    return access.map((AttachmentAccess value) => value.attachment);
  }

  /// 同 [getAttachment]，但同时返回响应头 `X-Attachment-Delete-Token`
  /// 中的短期删除令牌，供上传者/管理员删除附件时提交给主机数据面。
  Future<Result<AttachmentAccess>> getAttachmentAccess(String attachmentId) {
    String? deleteToken;
    return _call<AttachmentAccess>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/attachments/${requireUuid(attachmentId, 'attachmentId')}',
        auth: AuthRequirement.required,
      ),
      (Object? raw) => AttachmentAccess(
        attachment: Attachment.fromJson(raw, path: 'attachment'),
        deleteToken: deleteToken,
      ),
      onHeaders: (Map<String, String> headers) {
        deleteToken = parseAttachmentDeleteToken(headers);
      },
    );
  }

  static void _requireAttachmentSize(int sizeBytes, String name) {
    if (sizeBytes < 0 || sizeBytes > Contract.maxAttachmentBytes) {
      throw const ApiValidationException('sizeBytes 必须在 0..5000000000 之间');
    }
  }
}
