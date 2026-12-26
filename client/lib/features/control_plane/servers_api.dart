/// 服务器注册、发现、心跳、成员与审核 API（`docs/contracts/paths/servers.yaml`，16 个端点）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/enums.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';

class ServersApi {
  ServersApi(this._call);

  final ApiCaller _call;

  /// `GET /v1/servers`：发现公开服务器（cursor 分页）。
  Future<Result<Page<ServerSummary>>> discover({String? cursor, int? limit}) {
    return _call<Page<ServerSummary>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/servers',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.none,
      ),
      (Object? raw) => Page<ServerSummary>.fromJson(
        raw,
        parseItem: (Object? item) => ServerSummary.fromJson(item, path: 'servers[]'),
        path: 'servers',
      ),
    );
  }

  /// `GET /v1/servers/mine`：当前用户拥有/加入的服务器（忽略心跳与
  /// discovery_visible，离线或隐藏的服务器也会返回；`server.status` 为真实在线状态）。
  Future<Result<Page<MyServer>>> mine() {
    return _call<Page<MyServer>>(
      () => const ApiRequestSpec(
        method: 'GET',
        path: '/v1/servers/mine',
        auth: AuthRequirement.required,
      ),
      (Object? raw) => Page<MyServer>.fromJson(
        raw,
        parseItem: (Object? item) => MyServer.fromJson(item, path: 'mine[]'),
        path: 'mine',
      ),
    );
  }

  /// `POST /v1/servers`：创建服务器并获取一次性主机注册令牌。
  Future<Result<ServerEnrollmentResult>> create(
    CreateServerRequest request, {
    String? idempotencyKey,
  }) {
    return _call<ServerEnrollmentResult>(
      () {
        requireLength(request.name, 'name', min: 1, max: 64);
        optionalLength(request.description, 'description', max: 500);
        optionalLength(request.region, 'region', max: 32);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/servers',
          body: request.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => ServerEnrollmentResult.fromJson(raw, path: 'serverEnrollment'),
    );
  }

  /// `POST /v1/servers/register`：Go 主机以 Enrollment Token 完成注册。
  Future<Result<ServerHostEnrollmentResult>> enrollHost(
    HostEnrollRequest request, {
    required String enrollmentToken,
    String? idempotencyKey,
  }) {
    return _call<ServerHostEnrollmentResult>(
      () {
        if (!isWssUrl(request.livekitUrl)) {
          throw const ApiValidationException('livekitUrl 必须是 wss:// 地址');
        }
        optionalLength(request.publicHost, 'publicHost', max: 253);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/servers/register',
          body: request.toJson(),
          auth: AuthRequirement.bearer,
          bearerToken: enrollmentToken,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => ServerHostEnrollmentResult.fromJson(raw, path: 'serverHostEnrollment'),
    );
  }

  /// `GET /v1/servers/{serverId}`：获取服务器公开元数据。
  Future<Result<Server>> get(String serverId) {
    return _call<Server>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/servers/${requireUuid(serverId, 'serverId')}',
        auth: AuthRequirement.none,
      ),
      (Object? raw) => Server.fromJson(raw, path: 'server'),
    );
  }

  /// `PATCH /v1/servers/{serverId}`：服主更新服务器信息与限额。
  Future<Result<Server>> update(String serverId, UpdateServerRequest request) {
    return _call<Server>(
      () {
        final String id = requireUuid(serverId, 'serverId');
        if (request.name != null) {
          requireLength(request.name!, 'name', min: 1, max: 64);
        }
        optionalLength(request.description, 'description', max: 500);
        if (request.region != null) {
          optionalLength(request.region!.value, 'region', max: 32);
        }
        final UpdateServerLimits? limits = request.limits;
        if (limits != null) {
          _requireAtLeast(limits.maxConcurrentUsers, 'limits.maxConcurrentUsers', 1);
          _requireAtLeast(limits.maxChannels, 'limits.maxChannels', 1);
          _requireAtLeast(limits.maxLivestreams, 'limits.maxLivestreams', 0);
          if (limits.maxUploadBytesPerUser != null) {
            _requireAtLeast(limits.maxUploadBytesPerUser!.value, 'limits.maxUploadBytesPerUser', 1);
          }
          if (limits.maxDownloadBytesPerUser != null) {
            _requireAtLeast(
              limits.maxDownloadBytesPerUser!.value,
              'limits.maxDownloadBytesPerUser',
              1,
            );
          }
        }
        return ApiRequestSpec(
          method: 'PATCH',
          path: '/v1/servers/$id',
          body: request.toJson(),
          auth: AuthRequirement.required,
        );
      },
      (Object? raw) => Server.fromJson(raw, path: 'server'),
    );
  }

  /// `DELETE /v1/servers/{serverId}`：服主删除服务器。
  Future<Result<void>> delete(String serverId) {
    return _call<void>(
      () => ApiRequestSpec(
        method: 'DELETE',
        path: '/v1/servers/${requireUuid(serverId, 'serverId')}',
        auth: AuthRequirement.required,
      ),
      (Object? _) {},
    );
  }

  /// `POST /v1/servers/{serverId}/rotate-host-token`：轮换主机令牌。
  Future<Result<HostTokenRotationResult>> rotateHostToken(
    String serverId, {
    String? idempotencyKey,
  }) {
    return _call<HostTokenRotationResult>(
      () => ApiRequestSpec(
        method: 'POST',
        path: '/v1/servers/${requireUuid(serverId, 'serverId')}/rotate-host-token',
        auth: AuthRequirement.required,
        idempotency: IdempotencyRequirement.required,
        idempotencyKey: idempotencyKey,
      ),
      (Object? raw) => HostTokenRotationResult.fromJson(raw, path: 'hostTokenRotation'),
    );
  }

  /// `POST /v1/servers/{serverId}/heartbeat`：Go 主机以 Host Token 上报心跳。
  Future<Result<HeartbeatResult>> heartbeat(
    String serverId,
    ServerHeartbeatRequest request, {
    required String hostToken,
  }) {
    return _call<HeartbeatResult>(
      () {
        final String id = requireUuid(serverId, 'serverId');
        _requireAtLeast(request.onlineUsers, 'onlineUsers', 0);
        _requireAtLeast(request.activeRooms, 'activeRooms', 0);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/servers/$id/heartbeat',
          body: request.toJson(),
          auth: AuthRequirement.bearer,
          bearerToken: hostToken,
          idempotency: IdempotencyRequirement.notRequired,
        );
      },
      (Object? raw) => HeartbeatResult.fromJson(raw, path: 'heartbeat'),
    );
  }

  /// `GET /v1/servers/{serverId}/members`：服务器成员列表（cursor 分页）。
  Future<Result<Page<Member>>> listMembers(
    String serverId, {
    String? cursor,
    int? limit,
  }) {
    return _call<Page<Member>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/servers/${requireUuid(serverId, 'serverId')}/members',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.required,
      ),
      (Object? raw) => Page<Member>.fromJson(
        raw,
        parseItem: (Object? item) => Member.fromJson(item, path: 'members[]'),
        path: 'members',
      ),
    );
  }

  /// `PATCH /v1/servers/{serverId}/members/{userId}`：设置服务器成员角色。
  Future<Result<Member>> setMemberRole(String serverId, String userId, ServerRole role) {
    return _call<Member>(
      () {
        final String sid = requireUuid(serverId, 'serverId');
        final String uid = requireUuid(userId, 'userId');
        if (role == ServerRole.unknown) {
          throw const ApiValidationException('role 不受支持');
        }
        return ApiRequestSpec(
          method: 'PATCH',
          path: '/v1/servers/$sid/members/$uid',
          body: SetMemberRoleRequest(role: role).toJson(),
          auth: AuthRequirement.required,
        );
      },
      (Object? raw) => Member.fromJson(raw, path: 'member'),
    );
  }

  /// `DELETE /v1/servers/{serverId}/members/{userId}`：踢出成员。
  Future<Result<void>> kickMember(String serverId, String userId) {
    return _call<void>(
      () => ApiRequestSpec(
        method: 'DELETE',
        path: '/v1/servers/${requireUuid(serverId, 'serverId')}'
            '/members/${requireUuid(userId, 'userId')}',
        auth: AuthRequirement.required,
      ),
      (Object? _) {},
    );
  }

  /// `POST /v1/servers/{serverId}/bans`：创建服务器级封禁。
  Future<Result<ModerationRecord>> createBan(
    String serverId,
    ModerationRequest request, {
    String? idempotencyKey,
  }) {
    return _moderation('bans', serverId, request, idempotencyKey: idempotencyKey);
  }

  /// `DELETE /v1/servers/{serverId}/bans/{userId}`：解除封禁。
  Future<Result<void>> revokeBan(String serverId, String userId) {
    return _revokeModeration('bans', serverId, userId);
  }

  /// `POST /v1/servers/{serverId}/mutes`：创建服务器级禁言。
  Future<Result<ModerationRecord>> createMute(
    String serverId,
    ModerationRequest request, {
    String? idempotencyKey,
  }) {
    return _moderation('mutes', serverId, request, idempotencyKey: idempotencyKey);
  }

  /// `DELETE /v1/servers/{serverId}/mutes/{userId}`：解除禁言。
  Future<Result<void>> revokeMute(String serverId, String userId) {
    return _revokeModeration('mutes', serverId, userId);
  }

  Future<Result<ModerationRecord>> _moderation(
    String collection,
    String serverId,
    ModerationRequest request, {
    String? idempotencyKey,
  }) {
    return _call<ModerationRecord>(
      () {
        final String id = requireUuid(serverId, 'serverId');
        requireUuid(request.userId, 'userId');
        if (request.reason != null) {
          optionalLength(request.reason!.value, 'reason', max: 280);
        }
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/servers/$id/$collection',
          body: request.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => ModerationRecord.fromJson(raw, path: 'moderation'),
    );
  }

  Future<Result<void>> _revokeModeration(String collection, String serverId, String userId) {
    return _call<void>(
      () => ApiRequestSpec(
        method: 'DELETE',
        path: '/v1/servers/${requireUuid(serverId, 'serverId')}'
            '/$collection/${requireUuid(userId, 'userId')}',
        auth: AuthRequirement.required,
      ),
      (Object? _) {},
    );
  }

  static void _requireAtLeast(int? value, String name, int min) {
    if (value != null && value < min) {
      throw ApiValidationException('$name 不能小于 $min');
    }
  }
}
