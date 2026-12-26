/// 个人资料控制器：头像选图 → 本地裁切压缩 → 上传 → 本地会话刷新。
///
/// 不在界面提供头像 URL 输入；只接受本地图片字节。
library;

import 'package:flutter/foundation.dart';

import '../../core/errors.dart';
import '../auth/auth_controller.dart';
import '../auth/auth_models.dart';
import 'avatar_processor.dart';
import 'profile_api.dart';

class ProfileController extends ChangeNotifier {
  ProfileController({
    required ProfileApi api,
    required AuthController auth,
  })  : _api = api,
        _auth = auth;

  final ProfileApi _api;
  final AuthController _auth;

  bool _busy = false;
  AppError? _error;
  Uint8List? _localBytes;

  bool get busy => _busy;
  AppError? get error => _error;
  String? get errorText => _error?.safeMessage;

  AuthUser? get user => _auth.user;

  /// 最近一次本端裁切后的头像字节（上传成功后用于本地即时刷新）。
  Uint8List? get localBytes => _localBytes;

  /// 上传头像：本地魔数校验 → 256 方形裁切 → dataURL → `PATCH /api/voice/me`。
  Future<bool> updateAvatar(Uint8List source) async {
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      if (!AvatarProcessor.hasSupportedMagicBytes(source)) {
        throw AvatarProcessException('仅支持 JPG / PNG / WebP 图片');
      }
      final AvatarProcessResult processed = AvatarProcessor.process(source);
      final String dataUrl = AvatarProcessor.toDataUrl(processed);
      _localBytes = processed.bytes;
      final AuthUser user = await _api.updateMe(avatarDataUrl: dataUrl);
      await _auth.updateUser(user);
      _busy = false;
      notifyListeners();
      return true;
    } on AvatarProcessException catch (err) {
      _error = AppError(code: 'bad_image', message: err.message);
      _busy = false;
      notifyListeners();
      return false;
    } on AppError catch (err) {
      _error = err;
      _busy = false;
      notifyListeners();
      return false;
    } on Object catch (err) {
      _error = AppError.fromUnknown(err);
      _busy = false;
      notifyListeners();
      return false;
    }
  }

  /// 更新昵称；站点规则：1~24 字符、不含 `<>`。
  Future<bool> updateDisplayName(String displayName) async {
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final AuthUser user =
          await _api.updateMe(displayName: displayName.trim());
      await _auth.updateUser(user);
      _busy = false;
      notifyListeners();
      return true;
    } on AppError catch (err) {
      _error = err;
      _busy = false;
      notifyListeners();
      return false;
    } on Object catch (err) {
      _error = AppError.fromUnknown(err);
      _busy = false;
      notifyListeners();
      return false;
    }
  }

  void clearError() {
    if (_error == null) return;
    _error = null;
    notifyListeners();
  }
}
