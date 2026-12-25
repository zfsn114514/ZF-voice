/// ZFVoice v1 请求体模型（docs/contracts/schemas/requests.json）。
///
/// `toJson()` 只输出契约字段并省略未提供的可选字段；可空且需要区分
/// “未提供”与“显式 null”（清空）的 PATCH 字段使用 [Present] 包装。
library;

import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/enums.dart';

/// 显式提供字段值（包括显式 null）的包装，用于 PATCH 的可空字段。
class Present<T> {
  const Present(this.value);

  final T value;
}

String? _time(DateTime? value) =>
    value == null ? null : formatRfc3339Utc(value.toUtc());

class RegisterRequest {
  const RegisterRequest({
    required this.username,
    required this.displayName,
    required this.password,
    this.invitationCode,
  });

  final String username;
  final String displayName;
  final String password;
  final String? invitationCode;

  Map<String, Object?> toJson() => <String, Object?>{
        'username': username,
        'displayName': displayName,
        'password': password,
        if (invitationCode != null) 'invitationCode': invitationCode,
      };
}

class LoginRequest {
  const LoginRequest({required this.username, required this.password});

  final String username;
  final String password;

  Map<String, Object?> toJson() => <String, Object?>{
        'username': username,
        'password': password,
      };
}

class ChangePasswordRequest {
  const ChangePasswordRequest({required this.currentPassword, required this.newPassword});

  final String currentPassword;
  final String newPassword;

  Map<String, Object?> toJson() => <String, Object?>{
        'currentPassword': currentPassword,
        'newPassword': newPassword,
      };
}

class OAuthStartRequest {
  const OAuthStartRequest({required this.redirectUri});

  final String redirectUri;

  Map<String, Object?> toJson() => <String, Object?>{'redirectUri': redirectUri};
}

class OAuthCallbackRequest {
  const OAuthCallbackRequest({required this.code, required this.state, this.codeVerifier});

  final String code;
  final String state;
  final String? codeVerifier;

  Map<String, Object?> toJson() => <String, Object?>{
        'code': code,
        'state': state,
        if (codeVerifier != null) 'codeVerifier': codeVerifier,
      };
}

class OAuthLinkRequest {
  const OAuthLinkRequest({required this.linkToken});

  final String linkToken;

  Map<String, Object?> toJson() => <String, Object?>{'linkToken': linkToken};
}

class CreateServerRequest {
  const CreateServerRequest({required this.name, this.description, this.region});

  final String name;
  final String? description;
  final String? region;

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        if (description != null) 'description': description,
        if (region != null) 'region': region,
      };
}

class HostEnrollRequest {
  const HostEnrollRequest({required this.livekitUrl, this.publicHost});

  final String livekitUrl;
  final String? publicHost;

  Map<String, Object?> toJson() => <String, Object?>{
        'livekitUrl': livekitUrl,
        if (publicHost != null) 'publicHost': publicHost,
      };
}

/// `UpdateServerRequest.limits`（所有字段可选）。
class UpdateServerLimits {
  const UpdateServerLimits({
    this.maxConcurrentUsers,
    this.maxChannels,
    this.maxLivestreams,
    this.maxUploadBytesPerUser,
    this.maxDownloadBytesPerUser,
  });

  final int? maxConcurrentUsers;
  final int? maxChannels;
  final int? maxLivestreams;
  final Present<int?>? maxUploadBytesPerUser;
  final Present<int?>? maxDownloadBytesPerUser;

  Map<String, Object?> toJson() => <String, Object?>{
        if (maxConcurrentUsers != null) 'maxConcurrentUsers': maxConcurrentUsers,
        if (maxChannels != null) 'maxChannels': maxChannels,
        if (maxLivestreams != null) 'maxLivestreams': maxLivestreams,
        if (maxUploadBytesPerUser != null)
          'maxUploadBytesPerUser': maxUploadBytesPerUser!.value,
        if (maxDownloadBytesPerUser != null)
          'maxDownloadBytesPerUser': maxDownloadBytesPerUser!.value,
      };
}

class UpdateServerRequest {
  const UpdateServerRequest({
    this.name,
    this.description,
    this.region,
    this.discoveryVisible,
    this.limits,
  });

  final String? name;
  final String? description;
  final Present<String?>? region;
  final bool? discoveryVisible;
  final UpdateServerLimits? limits;

  Map<String, Object?> toJson() => <String, Object?>{
        if (name != null) 'name': name,
        if (description != null) 'description': description,
        if (region != null) 'region': region!.value,
        if (discoveryVisible != null) 'discoveryVisible': discoveryVisible,
        if (limits != null) 'limits': limits!.toJson(),
      };
}

class SetMemberRoleRequest {
  const SetMemberRoleRequest({required this.role});

  final ServerRole role;

  Map<String, Object?> toJson() => <String, Object?>{'role': role.wireValue};
}

class ModerationRequest {
  const ModerationRequest({
    required this.userId,
    this.reason,
    this.expiresAt,
  });

  final String userId;
  final Present<String?>? reason;
  final Present<DateTime?>? expiresAt;

  Map<String, Object?> toJson() => <String, Object?>{
        'userId': userId,
        if (reason != null) 'reason': reason!.value,
        if (expiresAt != null) 'expiresAt': _time(expiresAt!.value),
      };
}

class ChannelWriteRequest {
  const ChannelWriteRequest({
    this.name,
    this.topic,
    this.visibility,
    this.password,
    this.whitelistEnabled,
    this.maxMembers,
  });

  final String? name;
  final String? topic;
  final ChannelVisibility? visibility;
  final Present<String?>? password;
  final bool? whitelistEnabled;
  final Present<int?>? maxMembers;

  Map<String, Object?> toJson() => <String, Object?>{
        if (name != null) 'name': name,
        if (topic != null) 'topic': topic,
        if (visibility != null && visibility != ChannelVisibility.unknown)
          'visibility': visibility!.wireValue,
        if (password != null) 'password': password!.value,
        if (whitelistEnabled != null) 'whitelistEnabled': whitelistEnabled,
        if (maxMembers != null) 'maxMembers': maxMembers!.value,
      };
}

class JoinChannelRequest {
  const JoinChannelRequest({this.channelPassword});

  final String? channelPassword;

  Map<String, Object?> toJson() => <String, Object?>{'channelPassword': channelPassword};
}

class PostMessageRequest {
  const PostMessageRequest({required this.content, this.attachmentIds = const <String>[]});

  final String content;
  final List<String> attachmentIds;

  Map<String, Object?> toJson() => <String, Object?>{
        'content': content,
        'attachmentIds': attachmentIds,
      };
}

class UploadAuthorizationRequest {
  const UploadAuthorizationRequest({
    required this.filename,
    required this.mimeType,
    required this.sizeBytes,
    required this.sha256Hex,
  });

  final String filename;
  final String mimeType;
  final int sizeBytes;
  final String sha256Hex;

  Map<String, Object?> toJson() => <String, Object?>{
        'filename': filename,
        'mimeType': mimeType,
        'sizeBytes': sizeBytes,
        'sha256Hex': sha256Hex,
      };
}

class CreateUploadSessionRequest {
  const CreateUploadSessionRequest({
    required this.filename,
    required this.mimeType,
    required this.totalBytes,
    required this.sha256Hex,
  });

  final String filename;
  final String mimeType;
  final int totalBytes;
  final String sha256Hex;

  Map<String, Object?> toJson() => <String, Object?>{
        'filename': filename,
        'mimeType': mimeType,
        'totalBytes': totalBytes,
        'sha256Hex': sha256Hex,
      };
}

class CompleteUploadRequest {
  const CompleteUploadRequest({
    required this.totalBytes,
    required this.sha256Hex,
    required this.filename,
    required this.mimeType,
  });

  final int totalBytes;
  final String sha256Hex;
  final String filename;
  final String mimeType;

  Map<String, Object?> toJson() => <String, Object?>{
        'totalBytes': totalBytes,
        'sha256Hex': sha256Hex,
        'filename': filename,
        'mimeType': mimeType,
      };
}

class IssueLiveKitTokenRequest {
  const IssueLiveKitTokenRequest({this.requestedTtlSeconds});

  final int? requestedTtlSeconds;

  Map<String, Object?> toJson() => <String, Object?>{
        if (requestedTtlSeconds != null) 'requestedTtlSeconds': requestedTtlSeconds,
      };
}

class ServerHeartbeatRequest {
  const ServerHeartbeatRequest({
    required this.livekitHealthy,
    required this.serverTime,
    this.onlineUsers,
    this.activeRooms,
  });

  final bool livekitHealthy;
  final DateTime serverTime;
  final int? onlineUsers;
  final int? activeRooms;

  Map<String, Object?> toJson() => <String, Object?>{
        'livekitHealthy': livekitHealthy,
        'serverTime': _time(serverTime),
        if (onlineUsers != null) 'onlineUsers': onlineUsers,
        if (activeRooms != null) 'activeRooms': activeRooms,
      };
}

class LivestreamHeartbeatRequest {
  const LivestreamHeartbeatRequest({this.viewerCount});

  final int? viewerCount;

  Map<String, Object?> toJson() => <String, Object?>{
        if (viewerCount != null) 'viewerCount': viewerCount,
      };
}

class CreateLivestreamRequestRequest {
  const CreateLivestreamRequestRequest({
    required this.channelId,
    required this.title,
    this.coverUrl,
  });

  final String channelId;
  final String title;
  final String? coverUrl;

  Map<String, Object?> toJson() => <String, Object?>{
        'channelId': channelId,
        'title': title,
        if (coverUrl != null) 'coverUrl': coverUrl,
      };
}

class LivestreamDecisionRequest {
  const LivestreamDecisionRequest({
    required this.approved,
    this.title,
    this.coverUrl,
    this.reason,
  });

  final bool approved;
  final String? title;
  final Present<String?>? coverUrl;
  final Present<String?>? reason;

  Map<String, Object?> toJson() => <String, Object?>{
        'approved': approved,
        if (title != null) 'title': title,
        if (coverUrl != null) 'coverUrl': coverUrl!.value,
        if (reason != null) 'reason': reason!.value,
      };
}

class ReportLivestreamRequest {
  const ReportLivestreamRequest({required this.reason});

  final String reason;

  Map<String, Object?> toJson() => <String, Object?>{'reason': reason};
}

class UpdateProfileRequest {
  const UpdateProfileRequest({
    required this.expectedVersion,
    this.displayName,
    this.avatarUrl,
    this.bio,
    this.statusMessage,
  });

  final int expectedVersion;
  final String? displayName;
  final Present<String?>? avatarUrl;
  final String? bio;
  final String? statusMessage;

  Map<String, Object?> toJson() => <String, Object?>{
        'expectedVersion': expectedVersion,
        if (displayName != null) 'displayName': displayName,
        if (avatarUrl != null) 'avatarUrl': avatarUrl!.value,
        if (bio != null) 'bio': bio,
        if (statusMessage != null) 'statusMessage': statusMessage,
      };
}
