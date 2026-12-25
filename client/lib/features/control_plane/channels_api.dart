/// 频道与频道成员/白名单 API（`docs/contracts/paths/channels.yaml`，9 个端点）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/enums.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';

class ChannelsApi {
  ChannelsApi(this._call);

  final ApiCaller _call;

  /// `GET /v1/servers/{serverId}/channels`：服务器频道列表（按可见性过滤）。
  Future<Result<Page<Channel>>> list(String serverId, {String? cursor, int? limit}) {
    return _call<Page<Channel>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/servers/${requireUuid(serverId, 'serverId')}/channels',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.optional,
      ),
      (Object? raw) => Page<Channel>.fromJson(
        raw,
        parseItem: (Object? item) => Channel.fromJson(item, path: 'channels[]'),
        path: 'channels',
      ),
    );
  }

  /// `POST /v1/servers/{serverId}/channels`：创建频道（服主/管理员）。
  Future<Result<Channel>> create(
    String serverId,
    ChannelWriteRequest request, {
    String? idempotencyKey,
  }) {
    return _call<Channel>(
      () {
        final String id = requireUuid(serverId, 'serverId');
        _validateWrite(request, isCreate: true);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/servers/$id/channels',
          body: request.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => Channel.fromJson(raw, path: 'channel'),
    );
  }

  /// `GET /v1/channels/{channelId}`：获取频道详情。
  Future<Result<Channel>> get(String channelId) {
    return _call<Channel>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/channels/${requireUuid(channelId, 'channelId')}',
        auth: AuthRequirement.optional,
      ),
      (Object? raw) => Channel.fromJson(raw, path: 'channel'),
    );
  }

  /// `PATCH /v1/channels/{channelId}`：更新频道配置（服主/管理员）。
  Future<Result<Channel>> update(String channelId, ChannelWriteRequest request) {
    return _call<Channel>(
      () {
        final String id = requireUuid(channelId, 'channelId');
        _validateWrite(request, isCreate: false);
        return ApiRequestSpec(
          method: 'PATCH',
          path: '/v1/channels/$id',
          body: request.toJson(),
          auth: AuthRequirement.required,
        );
      },
      (Object? raw) => Channel.fromJson(raw, path: 'channel'),
    );
  }

  /// `DELETE /v1/channels/{channelId}`：删除频道（服主/管理员）。
  Future<Result<void>> delete(String channelId) {
    return _call<void>(
      () => ApiRequestSpec(
        method: 'DELETE',
        path: '/v1/channels/${requireUuid(channelId, 'channelId')}',
        auth: AuthRequirement.required,
      ),
      (Object? _) {},
    );
  }

  /// `POST /v1/channels/{channelId}/join`：加入频道（密码/白名单/封禁/容量由服务端校验）。
  Future<Result<ChannelJoinResult>> join(
    String channelId, {
    JoinChannelRequest? request,
    String? idempotencyKey,
  }) {
    return _call<ChannelJoinResult>(
      () {
        final String id = requireUuid(channelId, 'channelId');
        final JoinChannelRequest effective = request ?? const JoinChannelRequest();
        optionalLength(effective.channelPassword, 'channelPassword', max: 128);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/channels/$id/join',
          body: effective.toJson(),
          auth: AuthRequirement.optional,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => ChannelJoinResult.fromJson(raw, path: 'channelJoin'),
    );
  }

  /// `GET /v1/channels/{channelId}/members`：频道可见成员（cursor 分页）。
  Future<Result<Page<Member>>> listMembers(
    String channelId, {
    String? cursor,
    int? limit,
  }) {
    return _call<Page<Member>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/channels/${requireUuid(channelId, 'channelId')}/members',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.optional,
      ),
      (Object? raw) => Page<Member>.fromJson(
        raw,
        parseItem: (Object? item) => Member.fromJson(item, path: 'members[]'),
        path: 'members',
      ),
    );
  }

  /// `GET /v1/channels/{channelId}/whitelist`：读取频道白名单（服主/管理员）。
  Future<Result<Whitelist>> getWhitelist(String channelId) {
    return _call<Whitelist>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/channels/${requireUuid(channelId, 'channelId')}/whitelist',
        auth: AuthRequirement.required,
      ),
      (Object? raw) => Whitelist.fromJson(raw, path: 'whitelist'),
    );
  }

  /// `PUT /v1/channels/{channelId}/whitelist`：覆盖写入频道白名单。
  Future<Result<Whitelist>> putWhitelist(String channelId, Whitelist whitelist) {
    return _call<Whitelist>(
      () {
        final String id = requireUuid(channelId, 'channelId');
        if (whitelist.channelId != id) {
          throw const ApiValidationException('whitelist.channelId 必须与路径 channelId 一致');
        }
        requireUuidList(whitelist.userIds, 'userIds');
        return ApiRequestSpec(
          method: 'PUT',
          path: '/v1/channels/$id/whitelist',
          body: whitelist.toJson(),
          auth: AuthRequirement.required,
        );
      },
      (Object? raw) => Whitelist.fromJson(raw, path: 'whitelist'),
    );
  }

  static void _validateWrite(ChannelWriteRequest request, {required bool isCreate}) {
    final String? name = request.name;
    if (isCreate && name == null) {
      throw const ApiValidationException('创建频道必须提供 name');
    }
    if (name != null) {
      requireLength(name, 'name', min: 1, max: 64);
    }
    optionalLength(request.topic, 'topic', max: Contract.maxTopicLength);
    if (request.visibility == ChannelVisibility.unknown) {
      throw const ApiValidationException('visibility 不受支持');
    }
    if (request.password != null) {
      final String? password = request.password!.value;
      if (password != null) {
        requireLength(password, 'password', min: 8, max: 128);
      }
    }
    if (request.maxMembers != null) {
      final int? maxMembers = request.maxMembers!.value;
      if (maxMembers != null && maxMembers < 1) {
        throw const ApiValidationException('maxMembers 必须为正整数');
      }
    }
  }
}
