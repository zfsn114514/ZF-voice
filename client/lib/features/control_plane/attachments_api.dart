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
  Future<Result<Attachment>> getAttachment(String attachmentId) {
    return _call<Attachment>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/attachments/${requireUuid(attachmentId, 'attachmentId')}',
        auth: AuthRequirement.required,
      ),
      (Object? raw) => Attachment.fromJson(raw, path: 'attachment'),
    );
  }

  static void _requireAttachmentSize(int sizeBytes, String name) {
    if (sizeBytes < 0 || sizeBytes > Contract.maxAttachmentBytes) {
      throw const ApiValidationException('sizeBytes 必须在 0..5000000000 之间');
    }
  }
}
