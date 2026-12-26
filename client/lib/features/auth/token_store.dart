/// 令牌安全存储（spec 2.3.2 / FR-01 / 隐私约束）。
///
/// 约束：
/// - 只存会话令牌与必要的本地用户快照，绝不存明文密码；
/// - 生产实现走系统安全存储（Windows Credential Manager / Android Keystore）；
/// - 测试注入内存实现，不触碰原生插件。
library;

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'auth_models.dart';

abstract interface class TokenStore {
  Future<AuthSession?> read();
  Future<void> save(AuthSession session);
  Future<void> clear();
}

/// 内存实现：进程退出即丢失，供单元测试与未接安全存储的平台使用。
class MemoryTokenStore implements TokenStore {
  AuthSession? _session;

  @override
  Future<AuthSession?> read() async => _session;

  @override
  Future<void> save(AuthSession session) async => _session = session;

  @override
  Future<void> clear() async => _session = null;
}

/// 生产实现：`flutter_secure_storage` 落系统安全存储。
class SecureTokenStore implements TokenStore {
  SecureTokenStore({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  static const String _key = 'zfvoice.session.v1';

  @override
  Future<AuthSession?> read() async {
    final String? raw = await _storage.read(key: _key);
    if (raw == null || raw.isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return null;
      return AuthSession.fromJson(decoded);
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> save(AuthSession session) async {
    await _storage.write(
      key: _key,
      value: jsonEncode(session.toJson()),
    );
  }

  @override
  Future<void> clear() async {
    await _storage.delete(key: _key);
  }
}
