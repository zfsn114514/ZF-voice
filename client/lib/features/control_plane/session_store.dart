/// 当前登录会话与 Token 存储抽象。
///
/// 安全约束：明文 Session Token 只保存在内存中，不写入日志或明文磁盘文件；
/// 后续若接入系统安全存储（Windows DPAPI / Android Keystore），实现
/// [SessionStore] 接口即可替换 [InMemorySessionStore]。
library;

import 'package:zfvoice_client/features/control_plane/models.dart';

/// 已登录会话快照。
class AuthSession {
  const AuthSession({
    required this.user,
    required this.session,
    required this.sessionToken,
  });

  final User user;
  final Session session;

  /// 明文会话令牌，仅随登录/注册/轮换响应返回一次；不得写入日志。
  final String sessionToken;

  /// 本地判断令牌是否已过期（最终以服务端校验为准）。
  bool get isExpired => !session.expiresAt.isAfter(DateTime.now().toUtc());

  factory AuthSession.fromAuthResult(AuthResult result) => AuthSession(
        user: result.user,
        session: result.session,
        sessionToken: result.sessionToken,
      );
}

/// 会话存储接口。
abstract interface class SessionStore {
  AuthSession? get current;

  Future<void> save(AuthSession session);

  Future<void> clear();
}

/// 默认内存实现：进程退出即丢失（不落盘明文 Token）。
class InMemorySessionStore implements SessionStore {
  AuthSession? _current;

  @override
  AuthSession? get current => _current;

  @override
  Future<void> save(AuthSession session) async {
    _current = session;
  }

  @override
  Future<void> clear() async {
    _current = null;
  }
}
