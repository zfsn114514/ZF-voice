/// ZFVoice v1 API 契约客户端（Flutter/Dart）统一导出。
///
/// - 控制平面：`ControlPlaneClient`（56 个端点，见 `docs/contracts/paths/`）；
/// - 主机文件数据面：`HostDataClient` + `AttachmentUploader`（`/v1/host/*`，7 个端点）；
/// - 契约常量、模型、请求体、UUIDv7、SHA-256 与错误信封解析。
library;

export 'package:zfvoice_client/features/control_plane/api_client.dart';
export 'package:zfvoice_client/features/control_plane/api_request.dart';
export 'package:zfvoice_client/features/control_plane/api_transport.dart';
export 'package:zfvoice_client/features/control_plane/attachment_transfer.dart';
export 'package:zfvoice_client/features/control_plane/attachments_api.dart';
export 'package:zfvoice_client/features/control_plane/auth_api.dart';
export 'package:zfvoice_client/features/control_plane/channels_api.dart';
export 'package:zfvoice_client/features/control_plane/chat_api.dart';
export 'package:zfvoice_client/features/control_plane/contract.dart';
export 'package:zfvoice_client/features/control_plane/enums.dart';
export 'package:zfvoice_client/features/control_plane/error_envelope.dart';
export 'package:zfvoice_client/features/control_plane/host_data_client.dart';
export 'package:zfvoice_client/features/control_plane/json.dart';
export 'package:zfvoice_client/features/control_plane/livekit_api.dart';
export 'package:zfvoice_client/features/control_plane/livestreams_api.dart';
export 'package:zfvoice_client/features/control_plane/models.dart';
export 'package:zfvoice_client/features/control_plane/oauth_api.dart';
export 'package:zfvoice_client/features/control_plane/profile_api.dart';
export 'package:zfvoice_client/features/control_plane/requests.dart';
export 'package:zfvoice_client/features/control_plane/servers_api.dart';
export 'package:zfvoice_client/features/control_plane/session_store.dart';
export 'package:zfvoice_client/features/control_plane/sha256.dart';
export 'package:zfvoice_client/features/control_plane/uuid_v7.dart';
