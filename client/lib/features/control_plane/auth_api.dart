/// 账户与会话 API（`docs/contracts/paths/account.yaml`，9 个端点）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';
import 'package:zfvoice_client/features/control_plane/session_store.dart';

final RegExp _usernamePattern = RegExp(r'^[a-zA-Z0-9_-]{3,32}$');

/// 账户注册、登录、会话管理与账户删除。
class AuthApi {
  AuthApi(this._call, this._sessionStore);

  final ApiCaller _call;
  final SessionStore _sessionStore;

  /// `POST /v1/auth/register`：注册并自动保存会话。
  Future<Result<AuthResult>> register(RegisterRequest request, {String? idempotencyKey}) async {
    final Result<AuthResult> result = await _call<AuthResult>(
      () {
        if (!_usernamePattern.hasMatch(request.username)) {
          throw const ApiValidationException('username 必须为 3..32 位字母、数字、下划线或连字符');
        }
        requireLength(request.displayName, 'displayName', min: 1, max: Contract.maxDisplayNameLength);
        requireLength(request.password, 'password', min: Contract.minPasswordLength, max: Contract.maxPasswordLength);
        optionalLength(request.invitationCode, 'invitationCode', max: 64);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/auth/register',
          body: request.toJson(),
          auth: AuthRequirement.none,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => AuthResult.fromJson(raw, path: 'auth'),
    );
    await _saveOnSuccess(result);
    return result;
  }

  /// `POST /v1/auth/login`：登录并自动保存会话。
  Future<Result<AuthResult>> login(LoginRequest request, {String? idempotencyKey}) async {
    final Result<AuthResult> result = await _call<AuthResult>(
      () {
        requireLength(request.username, 'username', min: 1, max: 64);
        requireLength(request.password, 'password', min: 1, max: Contract.maxPasswordLength);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/auth/login',
          body: request.toJson(),
          auth: AuthRequirement.none,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => AuthResult.fromJson(raw, path: 'auth'),
    );
    await _saveOnSuccess(result);
    return result;
  }

  /// `POST /v1/auth/logout`：撤销当前会话。
  ///
  /// 服务端确认成功或明确返回 `unauthorized`/`expired`/`not_found` 时清除本地
  /// 会话；网络失败时保留本地会话以便重试。
  Future<Result<void>> logout() async {
    final Result<void> result = await _call<void>(
      () => const ApiRequestSpec(
        method: 'POST',
        path: '/v1/auth/logout',
        auth: AuthRequirement.required,
        idempotency: IdempotencyRequirement.notRequired,
      ),
      (Object? _) {},
    );
    if (result is ResultSuccess<void>) {
      await _sessionStore.clear();
    } else if (result is ResultFailure<void>) {
      final String code = result.error.code;
      if (code == ContractErrorCodes.unauthorized ||
          code == ContractErrorCodes.expired ||
          code == ContractErrorCodes.notFound) {
        await _sessionStore.clear();
      }
    }
    return result;
  }

  /// `GET /v1/auth/me`：获取当前用户。
  Future<Result<User>> me() {
    return _call<User>(
      () => const ApiRequestSpec(
        method: 'GET',
        path: '/v1/auth/me',
        auth: AuthRequirement.required,
      ),
      (Object? raw) => User.fromJson(raw, path: 'user'),
    );
  }

  /// `POST /v1/auth/sessions/refresh`：轮换当前 Token 并作废旧 Token。
  Future<Result<AuthResult>> refreshSession({String? idempotencyKey}) async {
    final Result<AuthResult> result = await _call<AuthResult>(
      () => ApiRequestSpec(
        method: 'POST',
        path: '/v1/auth/sessions/refresh',
        auth: AuthRequirement.required,
        idempotency: IdempotencyRequirement.required,
        idempotencyKey: idempotencyKey,
      ),
      (Object? raw) => AuthResult.fromJson(raw, path: 'auth'),
    );
    await _saveOnSuccess(result);
    return result;
  }

  /// `GET /v1/auth/sessions`：列出当前用户会话（cursor 分页）。
  Future<Result<Page<Session>>> listSessions({String? cursor, int? limit}) {
    return _call<Page<Session>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/auth/sessions',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.required,
      ),
      (Object? raw) => Page<Session>.fromJson(
        raw,
        parseItem: (Object? item) => Session.fromJson(item, path: 'sessions[]'),
        path: 'sessions',
      ),
    );
  }

  /// `DELETE /v1/auth/sessions/{sessionId}`：撤销指定会话。
  Future<Result<void>> revokeSession(String sessionId) async {
    final String id = requireUuid(sessionId, 'sessionId');
    final Result<void> result = await _call<void>(
      () => ApiRequestSpec(
        method: 'DELETE',
        path: '/v1/auth/sessions/$id',
        auth: AuthRequirement.required,
      ),
      (Object? _) {},
    );
    if (result is ResultSuccess<void> && _sessionStore.current?.session.sessionId == id) {
      await _sessionStore.clear();
    }
    return result;
  }

  /// `PATCH /v1/auth/password`：校验旧密码并修改密码（服务端撤销其他会话）。
  Future<Result<void>> changePassword(ChangePasswordRequest request) {
    return _call<void>(
      () {
        requireLength(request.currentPassword, 'currentPassword', min: 1, max: Contract.maxPasswordLength);
        requireLength(request.newPassword, 'newPassword', min: Contract.minPasswordLength, max: Contract.maxPasswordLength);
        return ApiRequestSpec(
          method: 'PATCH',
          path: '/v1/auth/password',
          body: request.toJson(),
          auth: AuthRequirement.required,
        );
      },
      (Object? _) {},
    );
  }

  /// `DELETE /v1/account`：删除当前账户；成功后清除本地会话。
  Future<Result<void>> deleteAccount() async {
    final Result<void> result = await _call<void>(
      () => const ApiRequestSpec(
        method: 'DELETE',
        path: '/v1/account',
        auth: AuthRequirement.required,
      ),
      (Object? _) {},
    );
    if (result is ResultSuccess<void>) {
      await _sessionStore.clear();
    }
    return result;
  }

  Future<void> _saveOnSuccess(Result<AuthResult> result) async {
    if (result is ResultSuccess<AuthResult>) {
      await _sessionStore.save(AuthSession.fromAuthResult(result.value));
    }
  }
}
