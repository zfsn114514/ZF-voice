import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/host_status/host_status.dart';

/// 受保护本机管理 IPC 客户端的**抽象接口**。
///
/// 状态：**仅接口契约，未实现真实连接。**
///
/// 后续任务范围（本轮不得伪造已连接或返回模拟状态）：
/// - Windows 命名管道 `\\.\pipe\ZFVoiceHost.Mgmt.v1` 真实连接与 4 字节大端
///   长度前缀帧编解码（单帧上限 64 KiB）；
/// - 握手、会话/递增 seq/请求 id/时间戳防重放、5s 握手与 10s 动作超时；
/// - 非提权 Flutter UI 的 UAC 提权交互或最小权限受限 broker（见 ADR-0001）；
/// - 以管理员身份运行管理客户端的视频/状态面板接入（见 ADR-0002）。
///
/// 要求：任何实现都必须返回 Go 侧真实快照；禁止返回硬编码「模拟状态」，
/// 禁止通过放宽管道 DACL 或读取回环 HTTP 管理路由绕过权限边界。
abstract interface class LocalManagementClient {
  /// 调用 `host.status`，返回五维完整快照。
  Future<Result<StatusSnapshot>> hostStatus();

  /// 调用 `livekit.status`，仅返回 LiveKit 进程与健康子树。
  Future<Result<LiveKitStatus>> liveKitStatus();
}
