import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:zfvoice_client/features/auth/auth_api.dart';
import 'package:zfvoice_client/features/auth/auth_controller.dart';
import 'package:zfvoice_client/features/auth/auth_models.dart';
import 'package:zfvoice_client/features/auth/token_store.dart';
import 'package:zfvoice_client/features/profile/profile_api.dart';
import 'package:zfvoice_client/features/profile/profile_controller.dart';

class _FakeProfileApi extends ProfileApi {
  _FakeProfileApi({this.deny = false})
      : super(siteBaseUrl: 'https://site.test');

  bool deny;
  AuthUser? returned;

  @override
  Future<AuthUser> updateMe({String? displayName, String? avatarDataUrl}) async {
    if (deny) {
      throw Exception('server down');
    }
    return returned ??
        const AuthUser(
          id: 'u1',
          username: 'zf',
          displayName: 'ZF试跑',
          role: AuthRole.user,
          avatarUrl: '/api/voice/avatars/u1',
        );
  }
}

Uint8List _pngBytes() {
  final img.Image source = img.Image(width: 256, height: 256);
  img.fill(source, color: img.ColorRgb8(30, 120, 200));
  return Uint8List.fromList(img.encodePng(source));
}

void main() {
  AuthController buildAuth() {
    final AuthController auth = AuthController(
      api: AuthApi(controlPlaneBaseUrl: 'https://mirror.test', siteBaseUrl: 'https://site.test'),
      tokenStore: MemoryTokenStore(),
    );
    auth.applySession(AuthSession(
      token: 'session-token',
      user: const AuthUser(
        id: 'u1',
        username: 'zf',
        displayName: '旧昵称',
        role: AuthRole.user,
      ),
    ));
    return auth;
  }

  group('ProfileController', () {
    test('上传成功：本地缓存处理后字节，会话刷新为站点回传用户', () async {
      final AuthController auth = buildAuth();
      final _FakeProfileApi api = _FakeProfileApi();
      final ProfileController controller = ProfileController(api: api, auth: auth);

      final bool ok = await controller.updateAvatar(_pngBytes());

      expect(ok, isTrue);
      expect(controller.localBytes, isNotNull);
      expect(auth.user?.avatarUrl, '/api/voice/avatars/u1');
      expect(controller.busy, isFalse);
    });

    test('非图片字节拒绝，不发请求，错误码 bad_image', () async {
      final AuthController auth = buildAuth();
      final _FakeProfileApi api = _FakeProfileApi();
      final ProfileController controller = ProfileController(api: api, auth: auth);

      final bool ok = await controller.updateAvatar(Uint8List.fromList(<int>[1, 2, 3]));

      expect(ok, isFalse);
      expect(controller.error?.code, 'bad_image');
      expect(auth.user?.avatarUrl, isNull);
    });

    test('服务端异常映射为脱敏错误，不抛出', () async {
      final AuthController auth = buildAuth();
      final _FakeProfileApi api = _FakeProfileApi(deny: true);
      final ProfileController controller = ProfileController(api: api, auth: auth);

      final bool ok = await controller.updateAvatar(_pngBytes());

      expect(ok, isFalse);
      expect(controller.error, isNotNull);
    });
  });
}
