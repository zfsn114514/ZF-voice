/// LiveKit 短期 Token 签发 API（`docs/contracts/paths/livekit.yaml`，1 个端点）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';

class LiveKitApi {
  LiveKitApi(this._call);

  final ApiCaller _call;

  /// `POST /v1/channels/{channelId}/livekit-token`：由服务端派生能力集合并签发 Token。
  ///
  /// 默认 TTL 600 秒，允许请求 60..900 秒；客户端不得自报角色或能力。
  Future<Result<LiveKitTokenResult>> issueToken(
    String channelId, {
    IssueLiveKitTokenRequest? request,
    String? idempotencyKey,
  }) {
    return _call<LiveKitTokenResult>(
      () {
        final String id = requireUuid(channelId, 'channelId');
        final IssueLiveKitTokenRequest effective = request ?? const IssueLiveKitTokenRequest();
        final int? ttl = effective.requestedTtlSeconds;
        if (ttl != null &&
            (ttl < Contract.minLiveKitTokenTtlSeconds || ttl > Contract.maxLiveKitTokenTtlSeconds)) {
          throw const ApiValidationException('requestedTtlSeconds 必须在 60..900 之间');
        }
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/channels/$id/livekit-token',
          body: effective.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => LiveKitTokenResult.fromJson(raw, path: 'livekitToken'),
    );
  }
}
