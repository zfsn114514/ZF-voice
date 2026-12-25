/// 用户资料同步 API（`docs/contracts/paths/profile.yaml`，3 个端点）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';

class ProfileApi {
  ProfileApi(this._call);

  final ApiCaller _call;

  /// `GET /v1/users/me/profile`：当前用户资料。
  Future<Result<UserProfile>> getMine() {
    return _call<UserProfile>(
      () => const ApiRequestSpec(
        method: 'GET',
        path: '/v1/users/me/profile',
        auth: AuthRequirement.required,
      ),
      (Object? raw) => UserProfile.fromJson(raw, path: 'profile'),
    );
  }

  /// `PATCH /v1/users/me/profile`：乐观并发更新资料（`If-Match` 版本号）。
  ///
  /// [version] 省略时使用 [UpdateProfileRequest.expectedVersion]；两者同时
  /// 提供且不一致时本地返回 `validation_error`。
  Future<Result<UserProfile>> updateMine(UpdateProfileRequest request, {int? version}) {
    return _call<UserProfile>(
      () {
        final int expected = request.expectedVersion;
        if (expected < 1) {
          throw const ApiValidationException('expectedVersion 必须 ≥ 1');
        }
        if (version != null && version != expected) {
          throw const ApiValidationException('version 与 expectedVersion 不一致');
        }
        if (request.displayName != null) {
          requireLength(request.displayName!, 'displayName', min: 1, max: Contract.maxDisplayNameLength);
        }
        if (request.avatarUrl != null) {
          final String? avatarUrl = request.avatarUrl!.value;
          if (avatarUrl != null && !isHttpsUrl(avatarUrl)) {
            throw const ApiValidationException('avatarUrl 必须是 https URL');
          }
        }
        optionalLength(request.bio, 'bio', max: 280);
        optionalLength(request.statusMessage, 'statusMessage', max: 120);
        return ApiRequestSpec(
          method: 'PATCH',
          path: '/v1/users/me/profile',
          body: request.toJson(),
          headers: <String, String>{ContractHeaders.ifMatch: '$expected'},
          auth: AuthRequirement.required,
        );
      },
      (Object? raw) => UserProfile.fromJson(raw, path: 'profile'),
    );
  }

  /// `GET /v1/users/{userId}/profile`：查看其他用户公开资料。
  Future<Result<UserProfile>> get(String userId) {
    return _call<UserProfile>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/users/${requireUuid(userId, 'userId')}/profile',
        auth: AuthRequirement.required,
      ),
      (Object? raw) => UserProfile.fromJson(raw, path: 'profile'),
    );
  }
}
