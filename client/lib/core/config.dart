/// 应用级非敏感常量。
///
/// 安全约束：本文件不得包含任何密钥、Token、DPAPI 密文、生产凭据或私密端点。
library;

abstract final class AppConfig {
  static const String appName = 'ZFVoice';
  static const String appDescription = '跨平台语音与社区客户端';

  /// 与 server/internal/hoststatus/types.go 的 SchemaVersion 一致。
  static const int statusSchemaVersion = 1;

  /// 与 server/internal/ipc/protocol.go 的 ProtocolVersion 一致。
  static const int ipcProtocolVersion = 1;

  /// 与 server/internal/hoststatus/aggregator.go 的 DefaultPublicReachabilityTTL 一致。
  static const Duration publicReachabilityCacheTtl = Duration(seconds: 15);

  /// 单个聊天附件上限：5,000,000,000 字节（十进制 5 GB）。
  /// 见 docs/DEVELOPMENT_SPEC.md 第 8 节与 docs/MIGRATION_AUDIT.md 第 12 节。
  static const int maxAttachmentBytes = 5000000000;

  /// 默认 Windows 管理命名管道端点（ADR-0001）。
  /// 仅供后续受保护 IPC 实现使用；当前客户端尚未连接该管道。
  static const String defaultWindowsPipeName = r'\\.\pipe\ZFVoiceHost.Mgmt.v1';

  /// 远端控制平面 API 基址：默认不内置，运行时由调用方注入。
  /// v1 契约客户端见 `features/control_plane/`（`ControlPlaneClient(baseUrl: ...)`），
  /// 只接受 HTTPS 或本机回环 HTTP；不得在源码中硬编码生产端点或凭据。
  static const String? controlPlaneBaseUrl = null;
}
