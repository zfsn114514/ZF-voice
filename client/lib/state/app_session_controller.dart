/// 应用会话控制器：登录、注册、退出与登录失效处理。
///
/// 会话令牌只保存在 `SessionStore`（默认内存实现）中，不写日志、不落盘。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/view_status.dart';

class AppSessionController extends ChangeNotifier {
  AppSessionController({required ControlPlaneClient client}) : _client = client;

  final ControlPlaneClient _client;

  /// 共享的控制平面客户端（整个应用只创建一次，退出时由宿主 `close()`）。
  ControlPlaneClient get client => _client;

  bool _busy = false;

  /// 登录/注册/退出请求进行中。
  bool get busy => _busy;

  AppError? _error;

  /// 最近一次账户操作失败（已脱敏）。
  AppError? get error => _error;

  AuthSession? get session => _client.sessionStore.current;

  bool get isAuthenticated => session != null;

  /// 登录；成功返回 true。
  Future<bool> login(
      {required String username, required String password}) async {
    _begin();
    final Result<AuthResult> result = await _client.auth.login(
      LoginRequest(username: username, password: password),
    );
    return _finish(result);
  }

  /// 注册并自动登录；成功返回 true。
  Future<bool> register({
    required String username,
    required String displayName,
    required String password,
    String? invitationCode,
  }) async {
    _begin();
    final Result<AuthResult> result = await _client.auth.register(
      RegisterRequest(
        username: username,
        displayName: displayName,
        password: password,
        invitationCode: invitationCode == null || invitationCode.isEmpty
            ? null
            : invitationCode,
      ),
    );
    return _finish(result);
  }

  /// 退出登录。服务端确认或会话已失效时清空本地会话；网络失败时保留会话。
  Future<bool> logout() async {
    _begin();
    final Result<void> result = await _client.auth.logout();
    return _finish(result);
  }

  /// 任意接口返回 401/`expired` 时清空本地会话并回到登录页。
  void reportUnauthorized() {
    if (_client.sessionStore.current == null) {
      return;
    }
    unawaited(_clearSession());
  }

  /// OAuth 回调已由 `OAuthApi` 写入会话后，通知界面刷新登录态。
  void refreshSession() {
    _busy = false;
    _error = null;
    notifyListeners();
  }

  /// 清除最近一次错误（例如切换登录/注册表单时）。
  void clearError() {
    if (_error == null) {
      return;
    }
    _error = null;
    notifyListeners();
  }

  Future<void> _clearSession() async {
    await _client.sessionStore.clear();
    notifyListeners();
  }

  void _begin() {
    _busy = true;
    _error = null;
    notifyListeners();
  }

  bool _finish<T>(Result<T> result) {
    _busy = false;
    _error = result is ResultFailure<T> ? result.error : null;
    notifyListeners();
    return result.isSuccess;
  }

  /// 供界面展示的错误文案。
  String? get errorText => _error == null ? null : describeError(_error!);
}
