import 'package:zfvoice_client/features/host_status/host_status.dart';

import 'package:zfvoice_client/features/local_management/ipc_models.dart';

/// 校验 host.status / livekit.status 的业务参数。
///
/// 与 server/internal/mgmtapi/actions.go 的 validateEmptyParams 语义一致：
/// 仅允许空参数、null 或空对象 `{}`；任何额外字段都返回
/// [IpcErrorCodes.badRequest]，且 Go 侧不会关闭当前健康会话。
/// 返回 null 表示参数合法。
IpcError? validateEmptyParams(Object? params) {
  if (params == null) {
    return null;
  }
  if (params is Map<String, Object?> && params.isEmpty) {
    return null;
  }
  return const IpcError(
    IpcErrorCodes.badRequest,
    'status actions accept no parameters',
  );
}

/// 构造 host.status / livekit.status 请求帧（仅模型，不负责发送）。
///
/// 与 server/internal/mgmtapi/actions.go 的 GetHostStatus / GetLiveKitStatus
/// 一致：params 固定为空对象 `{}`。
IpcRequest buildStatusRequest({
  required String action,
  required String id,
  required String session,
  required int seq,
  required String timestamp,
}) {
  final IpcError? parameterError = validateEmptyParams(<String, Object?>{});
  if (parameterError != null) {
    throw StateError('status request must have empty params');
  }
  return IpcRequest(
    version: IpcProtocol.version,
    type: 'request',
    id: id,
    session: session,
    seq: seq,
    timestamp: timestamp,
    action: action,
    params: <String, Object?>{},
  );
}

/// 按动作解析状态响应帧，并校验响应中的 bad_request 等错误语义。
///
/// 解析成功仅表示「响应格式合法」，不表示客户端已连接真实主机；
/// 真实连接属于后续任务。
StatusSnapshot parseHostStatusResponse(IpcResponse response) {
  if (!response.ok || response.error != null) {
    throw response.error ??
        const IpcError(IpcErrorCodes.handlerError, 'management action failed');
  }
  return StatusSnapshot.fromJson(response.result);
}

LiveKitStatus parseLiveKitStatusResponse(IpcResponse response) {
  if (!response.ok || response.error != null) {
    throw response.error ??
        const IpcError(IpcErrorCodes.handlerError, 'management action failed');
  }
  return LiveKitStatus.fromJson(response.result);
}
