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

  /// 单个聊天附件上限：8 MiB（与站点一致，spec FR-08 / AC-15）。
  static const int maxAttachmentBytes = 8 * 1024 * 1024;

  /// 头像本地选图原图上限：2 MiB（spec FR-11）。
  static const int maxAvatarSourceBytes = 2 * 1024 * 1024;

  /// 头像上传目标边长：256×256（spec FR-11）。
  static const int avatarTargetSize = 256;

  /// 单场直播观众软上限（spec 2.9 / FR-10）。
  static const int liveViewerSoftLimit = 20;

  /// 本地聊天缓存上限：每频道 200 条（spec 2.7 / FR-08）。
  static const int messageCacheLimitPerChannel = 200;

  /// 输入框字数上限：2000 字（spec AC-16；服务端历史更短，本地上限以需求为准）。
  static const int maxMessageChars = 2000;

  /// 默认 Windows 管理命名管道端点（ADR-0001）。
  /// 仅供后续受保护 IPC 实现使用；当前客户端尚未连接该管道。
  static const String defaultWindowsPipeName = r'\\.\pipe\ZFVoiceHost.Mgmt.v1';

  /// 远端控制平面 API 基址：默认不内置，运行时由调用方注入。
  /// v1 契约客户端见 `features/control_plane/`（`ControlPlaneClient(baseUrl: ...)`），
  /// 只接受 HTTPS 或本机回环 HTTP；不得在源码中硬编码生产端点或凭据。
  static const String? controlPlaneBaseUrl = null;
}
