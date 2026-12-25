import 'package:zfvoice_client/core/config.dart';
import 'package:zfvoice_client/core/errors.dart';

/// 受保护本机管理 IPC 的协议常量，镜像 server/internal/ipc。
///
/// 状态：仅为协议模型，客户端尚未建立真实命名管道连接。
abstract final class IpcProtocol {
  static const int version = AppConfig.ipcProtocolVersion;
  static const int minVersion = 1;
  static const int maxVersion = 1;
  static const int maxMessageBytes = 64 * 1024;
  static const String defaultWindowsPipeName = AppConfig.defaultWindowsPipeName;
  static const String frameTypeHello = 'hello';
  static const String frameTypeRequest = 'request';
  static const String frameTypeResponse = 'response';
}

/// A-02 中已冻结的状态查询动作名称（server/internal/hoststatus/types.go）。
abstract final class IpcActions {
  static const String hostStatus = 'host.status';
  static const String liveKitStatus = 'livekit.status';
}

/// 与 server/internal/ipc/errors.go 完全一致的错误码。
abstract final class IpcErrorCodes {
  static const String badRequest = 'bad_request';
  static const String unsupportedVersion = 'unsupported_version';
  static const String unauthorized = 'unauthorized';
  static const String forbidden = 'forbidden';
  static const String replayRejected = 'replay_rejected';
  static const String expired = 'expired';
  static const String rateLimited = 'rate_limited';
  static const String requestTimeout = 'request_timeout';
  static const String unknownAction = 'unknown_action';
  static const String handlerError = 'handler_error';
}

/// Go: ipc.Error（脱敏后的结构化协议错误）。
///
/// 继承 [AppError]，因此可直接作为 Result 的失败语义使用。
class IpcError extends AppError {
  const IpcError(String code, String message, {super.cause})
      : super(code: code, message: message);

  factory IpcError.fromJson(Object? raw) {
    if (raw is! Map<String, Object?>) {
      throw const FormatException('Expected JSON object for ipc.Error');
    }
    final Object? code = raw['code'];
    final Object? message = raw['message'];
    if (code is! String || message is! String) {
      throw const FormatException('ipc.Error requires code and message');
    }
    return IpcError(code, message);
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'code': code,
        'message': message,
      };
}

Map<String, Object?> _asMap(Object? raw, String field) {
  if (raw is Map<String, Object?>) {
    return raw;
  }
  throw FormatException('Expected JSON object for $field');
}

String _requireString(Map<String, Object?> json, String key) {
  final Object? value = json[key];
  if (value is String) {
    return value;
  }
  throw FormatException('Expected string for $key');
}

int _requireInt(Map<String, Object?> json, String key) {
  final Object? value = json[key];
  if (value is int) {
    return value;
  }
  throw FormatException('Expected int for $key');
}

bool _requireBool(Map<String, Object?> json, String key) {
  final Object? value = json[key];
  if (value is bool) {
    return value;
  }
  throw FormatException('Expected bool for $key');
}

/// Go: helloRequest（握手帧）。
class IpcHelloRequest {
  const IpcHelloRequest({
    required this.version,
    required this.type,
    required this.client,
    required this.nonce,
  });

  factory IpcHelloRequest.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'helloRequest');
    return IpcHelloRequest(
      version: _requireInt(json, 'version'),
      type: _requireString(json, 'type'),
      client: _requireString(json, 'client'),
      nonce: _requireString(json, 'nonce'),
    );
  }

  final int version;
  final String type;
  final String client;
  final String nonce;

  Map<String, Object?> toJson() => <String, Object?>{
        'version': version,
        'type': type,
        'client': client,
        'nonce': nonce,
      };
}

/// Go: helloResponse（握手响应）。
class IpcHelloResponse {
  const IpcHelloResponse({
    required this.version,
    required this.type,
    required this.ok,
    required this.serverTime,
    required this.minVersion,
    required this.maxVersion,
    this.session,
    this.serverNonce,
    this.clientNonce,
    this.peer,
    this.error,
  });

  factory IpcHelloResponse.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'helloResponse');
    return IpcHelloResponse(
      version: _requireInt(json, 'version'),
      type: _requireString(json, 'type'),
      ok: _requireBool(json, 'ok'),
      session: json['session'] as String?,
      serverNonce: json['server_nonce'] as String?,
      clientNonce: json['client_nonce'] as String?,
      serverTime: _requireString(json, 'server_time'),
      minVersion: _requireInt(json, 'min_version'),
      maxVersion: _requireInt(json, 'max_version'),
      peer: json['peer'] as Map<String, Object?>?,
      error: json['error'] == null
          ? null
          : IpcError.fromJson(json['error']),
    );
  }

  final int version;
  final String type;
  final bool ok;
  final String? session;
  final String? serverNonce;
  final String? clientNonce;
  final String serverTime;
  final int minVersion;
  final int maxVersion;
  final Map<String, Object?>? peer;
  final IpcError? error;

  Map<String, Object?> toJson() {
    final Map<String, Object?> json = <String, Object?>{
      'version': version,
      'type': type,
      'ok': ok,
      'server_time': serverTime,
      'min_version': minVersion,
      'max_version': maxVersion,
    };
    if (session != null && session!.isNotEmpty) {
      json['session'] = session;
    }
    if (serverNonce != null && serverNonce!.isNotEmpty) {
      json['server_nonce'] = serverNonce;
    }
    if (clientNonce != null && clientNonce!.isNotEmpty) {
      json['client_nonce'] = clientNonce;
    }
    if (peer != null) {
      json['peer'] = peer;
    }
    if (error != null) {
      json['error'] = error!.toJson();
    }
    return json;
  }
}

/// Go: apiRequest（动作帧）。
class IpcRequest {
  const IpcRequest({
    required this.version,
    required this.type,
    required this.id,
    required this.session,
    required this.seq,
    required this.timestamp,
    required this.action,
    this.params,
  });

  factory IpcRequest.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'apiRequest');
    return IpcRequest(
      version: _requireInt(json, 'version'),
      type: _requireString(json, 'type'),
      id: _requireString(json, 'id'),
      session: _requireString(json, 'session'),
      seq: _requireInt(json, 'seq'),
      timestamp: _requireString(json, 'timestamp'),
      action: _requireString(json, 'action'),
      params: json['params'],
    );
  }

  final int version;
  final String type;
  final String id;
  final String session;
  final int seq;
  final String timestamp;
  final String action;
  final Object? params;

  Map<String, Object?> toJson() {
    final Map<String, Object?> json = <String, Object?>{
      'version': version,
      'type': type,
      'id': id,
      'session': session,
      'seq': seq,
      'timestamp': timestamp,
      'action': action,
    };
    if (params != null) {
      json['params'] = params;
    }
    return json;
  }
}

/// Go: apiResponse（动作响应帧）。
class IpcResponse {
  const IpcResponse({
    required this.version,
    required this.type,
    required this.id,
    required this.ok,
    this.result,
    this.error,
  });

  factory IpcResponse.fromJson(Object? raw) {
    final Map<String, Object?> json = _asMap(raw, 'apiResponse');
    return IpcResponse(
      version: _requireInt(json, 'version'),
      type: _requireString(json, 'type'),
      id: _requireString(json, 'id'),
      ok: _requireBool(json, 'ok'),
      result: json['result'],
      error: json['error'] == null
          ? null
          : IpcError.fromJson(json['error']),
    );
  }

  final int version;
  final String type;
  final String id;
  final bool ok;
  final Object? result;
  final IpcError? error;

  Map<String, Object?> toJson() {
    final Map<String, Object?> json = <String, Object?>{
      'version': version,
      'type': type,
      'id': id,
      'ok': ok,
    };
    if (result != null) {
      json['result'] = result;
    }
    if (error != null) {
      json['error'] = error!.toJson();
    }
    return json;
  }
}
