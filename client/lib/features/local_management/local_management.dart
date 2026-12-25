/// 受保护本机管理 IPC 的抽象接口与请求/响应模型。
///
/// 仅定义契约；Windows UAC 提权交互、受限 broker 与真实命名管道连接
/// 属于后续任务，详见 docs/architecture/decisions/0001-local-management-ipc.md。
library;

export 'package:zfvoice_client/features/local_management/ipc_models.dart';
export 'package:zfvoice_client/features/local_management/local_management_client.dart';
export 'package:zfvoice_client/features/local_management/status_requests.dart';
