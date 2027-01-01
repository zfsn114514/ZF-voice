/// 认证控制器：会话状态、登录/注册/游客/社交交换、401 踢出（spec 2.3 / FR-02..05）。
///
/// 约束：
/// - 启动 [restore] 从安全存储恢复会话，不设登录墙；
/// - 只在内存持有明文令牌，落盘走 [TokenStore]；
/// - 注册不读取站点 registrationOpen（客户端永远可注册）；
/// - 401 时清会话回到未登录态，本地频道/聊天缓存保留。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/errors.dart';
import 'auth_api.dart';
import 'auth_models.dart';
import 'token_store.dart';

class AuthController extends ChangeNotifier {
  AuthController({required AuthApi api, required TokenStore tokenStore})
      : _api = api,
        _store = tokenStore;

  final AuthApi _api;
  final TokenStore _store;

  AuthSession? _session;
  bool _busy = false;
  AppError? _error;
  bool _restored = false;

  bool get busy => _busy;
  AppError? get error => _error;
  String? get errorText => _error?.safeMessage;
  AuthSession? get session => _session;
  AuthUser? get user => _session?.user;
  bool get isAuthenticated => _session != null;
  bool get isGuest => _session?.user.isGuest == true;
  bool get restored => _restored;

  /// 当前 Bearer 令牌；未登录为 null。
  String? get token => _session?.token;

  /// 当前内存中的本机会话凭证；不落盘，仅供本机 7882 换取 LiveKit 令牌。
  String? get localSession => _session?.localSession;

  /// 启动恢复：读取安全存储，失败回落到未登录态（不阻塞主界面）。
  Future<void> restore() async {
    try {
      _session = await _store.read();
    } on Object {
      _session = null;
    }
    _restored = true;
    notifyListeners();
    unawaited(_refreshLocalSession());
  }

  Future<bool> login({required String username, required String password}) =>
      _run(() => _api.login(username, password));

  Future<bool> register({
    required String username,
    required String displayName,
    required String password,
  }) =>
      _run(() => _api.register(
            username: username,
            displayName: displayName,
            password: password,
          ));

  Future<bool> guest() => _run(_api.guest);

  Future<bool> exchangeSocial(String code) => _run(() => _api.exchangeSocial(code));

  /// 持久化外部已拿到的会话（社交登录回环）。
  Future<void> applySession(AuthSession session) async {
    await _store.save(session);
    _session = session;
    _error = null;
    _busy = false;
    notifyListeners();
    unawaited(_refreshLocalSession());
  }

  /// 本地会话信息更新（如头像 / 昵称）后同步刷新并落盘。
  Future<void> updateUser(AuthUser user) async {
    final AuthSession? session = _session;
    if (session == null) return;
    _session = session.copyWith(user: user);
    await _store.save(_session!);
    notifyListeners();
  }

  /// 后台补齐内存中的本机会话凭证（站点 /api/voice/me）。
  /// 不阻塞登录主流程，凭证只留内存不落盘；会话已切换则放弃写回。
  Future<void> _refreshLocalSession() async {
    final AuthSession? session = _session;
    if (session == null || session.localSession != null) return;
    final String? local = await _api.fetchLocalSession(session.token);
    if (_session != session || local == null || local.isEmpty) return;
    _session = session.copyWith(localSession: local);
    notifyListeners();
  }

  /// 退出登录：清本地会话；网络失败不影响本地已清态。
  Future<void> logout() async {
    await _store.clear();
    _session = null;
    _error = null;
    notifyListeners();
  }

  /// 任意接口 401：清会话（AC-07），本地缓存不丢。
  void reportUnauthorized() {
    if (_session == null) return;
    _store.clear();
    _session = null;
    _error = null;
    notifyListeners();
  }

  void clearError() {
    if (_error == null) return;
    _error = null;
    notifyListeners();
  }

  Future<bool> _run(Future<AuthSession> Function() action) async {
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final AuthSession session = await action();
      await _store.save(session);
      _session = session;
      _busy = false;
      notifyListeners();
      unawaited(_refreshLocalSession());
      return true;
    } on AuthUnauthorized catch (err) {
      await _store.clear();
      _session = null;
      _error = err;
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
}
