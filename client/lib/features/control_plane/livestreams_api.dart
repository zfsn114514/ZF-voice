/// 跨服务器直播目录 API（`docs/contracts/paths/livestreams.yaml`，9 个端点）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';

class LivestreamsApi {
  LivestreamsApi(this._call);

  final ApiCaller _call;

  /// `GET /v1/livestreams`：公开直播目录（cursor 分页）。
  Future<Result<Page<Livestream>>> discover({String? cursor, int? limit}) {
    return _call<Page<Livestream>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/livestreams',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.none,
      ),
      (Object? raw) => Page<Livestream>.fromJson(
        raw,
        parseItem: (Object? item) => Livestream.fromJson(item, path: 'livestreams[]'),
        path: 'livestreams',
      ),
    );
  }

  /// `GET /v1/livestreams/{livestreamId}`：公开直播元数据。
  Future<Result<Livestream>> get(String livestreamId) {
    return _call<Livestream>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/livestreams/${requireUuid(livestreamId, 'livestreamId')}',
        auth: AuthRequirement.none,
      ),
      (Object? raw) => Livestream.fromJson(raw, path: 'livestream'),
    );
  }

  /// `POST /v1/servers/{serverId}/livestream-requests`：提交开播申请。
  Future<Result<LivestreamRequest>> request(
    String serverId,
    CreateLivestreamRequestRequest request, {
    String? idempotencyKey,
  }) {
    return _call<LivestreamRequest>(
      () {
        final String id = requireUuid(serverId, 'serverId');
        requireUuid(request.channelId, 'channelId');
        requireLength(request.title, 'title', min: 1, max: Contract.maxLivestreamTitleLength);
        _requireOptionalHttpsUrl(request.coverUrl, 'coverUrl');
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/servers/$id/livestream-requests',
          body: request.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => LivestreamRequest.fromJson(raw, path: 'livestreamRequest'),
    );
  }

  /// `GET /v1/servers/{serverId}/livestream-requests`：服主/管理员查看开播申请。
  Future<Result<Page<LivestreamRequest>>> listRequests(
    String serverId, {
    String? cursor,
    int? limit,
  }) {
    return _call<Page<LivestreamRequest>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/servers/${requireUuid(serverId, 'serverId')}/livestream-requests',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.required,
      ),
      (Object? raw) => Page<LivestreamRequest>.fromJson(
        raw,
        parseItem: (Object? item) => LivestreamRequest.fromJson(item, path: 'livestreamRequests[]'),
        path: 'livestreamRequests',
      ),
    );
  }

  /// `POST /v1/servers/{serverId}/livestream-requests/{requestId}/decision`：审批开播申请。
  Future<Result<LivestreamDecisionResult>> decide(
    String serverId,
    String requestId,
    LivestreamDecisionRequest request, {
    String? idempotencyKey,
  }) {
    return _call<LivestreamDecisionResult>(
      () {
        final String sid = requireUuid(serverId, 'serverId');
        final String rid = requireUuid(requestId, 'requestId');
        if (request.title != null) {
          requireLength(request.title!, 'title', min: 1, max: Contract.maxLivestreamTitleLength);
        }
        if (request.coverUrl != null) {
          _requireOptionalHttpsUrl(request.coverUrl!.value, 'coverUrl');
        }
        if (request.reason != null) {
          optionalLength(request.reason!.value, 'reason', max: Contract.maxReportReasonLength);
        }
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/servers/$sid/livestream-requests/$rid/decision',
          body: request.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => LivestreamDecisionResult.fromJson(raw, path: 'livestreamDecision'),
    );
  }

  /// `POST /v1/livestreams/{livestreamId}/heartbeat`：开播心跳与观看人数上报。
  Future<Result<LivestreamHeartbeatResult>> heartbeat(
    String livestreamId, {
    LivestreamHeartbeatRequest? request,
  }) {
    return _call<LivestreamHeartbeatResult>(
      () {
        final String id = requireUuid(livestreamId, 'livestreamId');
        final LivestreamHeartbeatRequest effective =
            request ?? const LivestreamHeartbeatRequest();
        final int? viewers = effective.viewerCount;
        if (viewers != null && viewers < 0) {
          throw const ApiValidationException('viewerCount 不能为负数');
        }
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/livestreams/$id/heartbeat',
          body: effective.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.notRequired,
        );
      },
      (Object? raw) => LivestreamHeartbeatResult.fromJson(raw, path: 'livestreamHeartbeat'),
    );
  }

  /// `POST /v1/livestreams/{livestreamId}/end`：结束直播。
  Future<Result<void>> end(String livestreamId) {
    return _call<void>(
      () => ApiRequestSpec(
        method: 'POST',
        path: '/v1/livestreams/${requireUuid(livestreamId, 'livestreamId')}/end',
        auth: AuthRequirement.required,
        idempotency: IdempotencyRequirement.notRequired,
      ),
      (Object? _) {},
    );
  }

  /// `POST /v1/livestreams/{livestreamId}/viewer-token`：获取 viewer-only LiveKit Token。
  Future<Result<LiveKitTokenResult>> issueViewerToken(
    String livestreamId, {
    String? idempotencyKey,
  }) {
    return _call<LiveKitTokenResult>(
      () => ApiRequestSpec(
        method: 'POST',
        path: '/v1/livestreams/${requireUuid(livestreamId, 'livestreamId')}/viewer-token',
        auth: AuthRequirement.optional,
        idempotency: IdempotencyRequirement.required,
        idempotencyKey: idempotencyKey,
      ),
      (Object? raw) => LiveKitTokenResult.fromJson(raw, path: 'livekitToken'),
    );
  }

  /// `POST /v1/livestreams/{livestreamId}/reports`：举报直播。
  Future<Result<LivestreamReport>> report(
    String livestreamId,
    ReportLivestreamRequest request, {
    String? idempotencyKey,
  }) {
    return _call<LivestreamReport>(
      () {
        final String id = requireUuid(livestreamId, 'livestreamId');
        requireLength(request.reason, 'reason', min: 1, max: Contract.maxReportReasonLength);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/livestreams/$id/reports',
          body: request.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => LivestreamReport.fromJson(raw, path: 'livestreamReport'),
    );
  }

  static void _requireOptionalHttpsUrl(String? value, String name) {
    if (value != null && !isHttpsUrl(value)) {
      throw ApiValidationException('$name 必须是 https URL');
    }
  }
}
