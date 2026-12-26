/// 令牌安全存储（spec 2.3.2 / FR-01 / 隐私约束）。
///
/// 约束：
/// - 只存会话令牌与必要的本地用户快照，绝不存明文密码；
/// - Windows：凭据管理器（纯 Dart FFI，无原生插件编译单元）；
/// - Android / 其它平台：`flutter_secure_storage`（Keystore / 系统钥匙串）。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:win32/win32.dart' as win32;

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

/// 生产实现：平台分派。
///
/// - Windows：凭据管理器 `CredReadW/CredWriteW/CredDeleteW`，会话 JSON 存凭据 Blob；
/// - 其它平台：`flutter_secure_storage`（Android Keystore / 系统钥匙串）。
class SecureTokenStore implements TokenStore {
  SecureTokenStore({
    FlutterSecureStorage? storage,
    this.targetName = 'zfvoice/client/token',
  })  : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;

  /// 凭据管理器目标名（Windows）。
  final String targetName;

  static const String _key = 'zfvoice.session.v1';

  @override
  Future<AuthSession?> read() async {
    if (Platform.isWindows) return _windowsRead();
    return _secureRead();
  }

  @override
  Future<void> save(AuthSession session) =>
      Platform.isWindows ? _windowsWrite(session) : _secureWrite(session);

  @override
  Future<void> clear() =>
      Platform.isWindows ? _windowsDelete() : _secureDelete();

  // ---- flutter_secure_storage（非 Windows） ----

  Future<AuthSession?> _secureRead() async {
    try {
      final String? raw = await _storage.read(key: _key);
      if (raw == null || raw.isEmpty) return null;
      return _decode(raw);
    } catch (_) {
      return null;
    }
  }

  Future<void> _secureWrite(AuthSession session) async {
    await _storage.write(key: _key, value: jsonEncode(session.toJson()));
  }

  Future<void> _secureDelete() async {
    try {
      await _storage.delete(key: _key);
    } catch (_) {
      // 清理失败不阻塞登出流程。
    }
  }

  // ---- Windows 凭据管理器（纯 FFI） ----

  AuthSession? _windowsRead() {
    final Pointer<Utf16> pName = targetName.toNativeUtf16();
    final Pointer<Pointer<win32.CREDENTIAL>> pCred =
        calloc<Pointer<win32.CREDENTIAL>>();
    try {
      final int ok =
          win32.CredRead(pName, win32.CRED_TYPE.CRED_TYPE_GENERIC, 0, pCred);
      if (ok != win32.TRUE) return null;
      final win32.CREDENTIAL cred = pCred.value.ref;
      final List<int> blob =
          cred.CredentialBlob.asTypedList(cred.CredentialBlobSize);
      final String raw = utf8.decode(blob, allowMalformed: true);
      win32.CredFree(pCred.value);
      return _decode(raw);
    } catch (_) {
      return null;
    } finally {
      calloc.free(pCred);
      calloc.free(pName);
    }
  }

  Future<void> _windowsWrite(AuthSession session) async {
    final List<int> blob = utf8.encode(jsonEncode(session.toJson()));
    final Pointer<Utf16> pName = targetName.toNativeUtf16();
    final Pointer<Utf16> pUser = 'zfvoice-client'.toNativeUtf16();
    final Pointer<Uint8> pBlob = calloc<Uint8>(blob.length);
    pBlob.asTypedList(blob.length).setAll(0, blob);
    final Pointer<win32.CREDENTIAL> pCred = calloc<win32.CREDENTIAL>();
    pCred.ref
      ..Type = win32.CRED_TYPE.CRED_TYPE_GENERIC
      ..TargetName = pName
      ..Persist = win32.CRED_PERSIST.CRED_PERSIST_LOCAL_MACHINE
      ..UserName = pUser
      ..CredentialBlob = pBlob
      ..CredentialBlobSize = blob.length;
    try {
      if (win32.CredWrite(pCred, 0) != win32.TRUE) {
        throw win32.WindowsException(
          win32.HRESULT_FROM_WIN32(win32.GetLastError()),
        );
      }
    } finally {
      calloc.free(pCred);
      calloc.free(pBlob);
      calloc.free(pUser);
      calloc.free(pName);
    }
  }

  Future<void> _windowsDelete() async {
    final Pointer<Utf16> pName = targetName.toNativeUtf16();
    try {
      win32.CredDelete(pName, win32.CRED_TYPE.CRED_TYPE_GENERIC, 0);
    } catch (_) {
      // 凭据不存在或删除失败均不阻塞登出。
    } finally {
      calloc.free(pName);
    }
  }

  AuthSession? _decode(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return AuthSession.fromJson(decoded.cast<String, Object?>());
    } on FormatException {
      return null;
    }
  }
}
