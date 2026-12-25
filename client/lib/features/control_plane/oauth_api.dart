/// OAuth 关联 API（`docs/contracts/paths/oauth.yaml`，5 个端点）。
library;

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_request.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/enums.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';
import 'package:zfvoice_client/features/control_plane/session_store.dart';

/// Google / GitHub / Steam 第三方登录与身份关联。
class OAuthApi {
  OAuthApi(this._call, this._sessionStore);

  final ApiCaller _call;
  final SessionStore _sessionStore;

  /// `POST /v1/auth/oauth/{provider}/start`：获取授权跳转地址与一次性 `state`。
  Future<Result<OAuthStartResult>> start(
    OAuthProvider provider,
    OAuthStartRequest request, {
    String? idempotencyKey,
  }) {
    return _call<OAuthStartResult>(
      () {
        final String segment = _providerSegment(provider);
        if (!isHttpsUrl(request.redirectUri)) {
          throw const ApiValidationException('redirectUri 必须是 https URL');
        }
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/auth/oauth/$segment/start',
          body: request.toJson(),
          auth: AuthRequirement.none,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => OAuthStartResult.fromJson(raw, path: 'oauthStart'),
    );
  }

  /// `POST /v1/auth/oauth/{provider}/callback`：完成授权回调。
  ///
  /// 仅当服务端不需要额外关联确认（`requiresLinkConfirmation == false`）时
  /// 自动保存返回的会话。
  Future<Result<OAuthCallbackResult>> callback(
    OAuthProvider provider,
    OAuthCallbackRequest request, {
    String? idempotencyKey,
  }) async {
    final Result<OAuthCallbackResult> result = await _call<OAuthCallbackResult>(
      () {
        final String segment = _providerSegment(provider);
        requireLength(request.code, 'code', min: 1, max: 512);
        requireLength(request.state, 'state', min: 16, max: 256);
        final String? verifier = request.codeVerifier;
        if (verifier != null) {
          requireLength(verifier, 'codeVerifier', min: 43, max: 128);
        }
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/auth/oauth/$segment/callback',
          body: request.toJson(),
          auth: AuthRequirement.none,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => OAuthCallbackResult.fromJson(raw, path: 'oauthCallback'),
    );
    if (result is ResultSuccess<OAuthCallbackResult> && !result.value.requiresLinkConfirmation) {
      await _sessionStore.save(
        AuthSession(
          user: result.value.user,
          session: result.value.session,
          sessionToken: result.value.sessionToken,
        ),
      );
    }
    return result;
  }

  /// `GET /v1/auth/oauth/identities`：列出当前用户已关联的第三方身份。
  Future<Result<Page<OAuthIdentity>>> listIdentities({String? cursor, int? limit}) {
    return _call<Page<OAuthIdentity>>(
      () => ApiRequestSpec(
        method: 'GET',
        path: '/v1/auth/oauth/identities',
        query: pageQuery(cursor: cursor, limit: limit),
        auth: AuthRequirement.required,
      ),
      (Object? raw) => Page<OAuthIdentity>.fromJson(
        raw,
        parseItem: (Object? item) => OAuthIdentity.fromJson(item, path: 'oauthIdentities[]'),
        path: 'oauthIdentities',
      ),
    );
  }

  /// `POST /v1/auth/oauth/link`：凭一次性 `linkToken` 显式确认关联。
  Future<Result<User>> confirmLink(OAuthLinkRequest request, {String? idempotencyKey}) {
    return _call<User>(
      () {
        requireLength(request.linkToken, 'linkToken', min: 16, max: 4096);
        return ApiRequestSpec(
          method: 'POST',
          path: '/v1/auth/oauth/link',
          body: request.toJson(),
          auth: AuthRequirement.required,
          idempotency: IdempotencyRequirement.required,
          idempotencyKey: idempotencyKey,
        );
      },
      (Object? raw) => User.fromJson(raw, path: 'user'),
    );
  }

  /// `DELETE /v1/auth/oauth/{provider}`：解除第三方身份关联。
  Future<Result<void>> unlink(OAuthProvider provider) {
    return _call<void>(
      () {
        final String segment = _providerSegment(provider);
        return ApiRequestSpec(
          method: 'DELETE',
          path: '/v1/auth/oauth/$segment',
          auth: AuthRequirement.required,
        );
      },
      (Object? _) {},
    );
  }

  static String _providerSegment(OAuthProvider provider) {
    if (provider == OAuthProvider.unknown) {
      throw const ApiValidationException('OAuth provider 不受支持');
    }
    return provider.wireValue;
  }
}
