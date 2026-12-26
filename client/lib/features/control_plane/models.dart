/// ZFVoice v1 远程 API 响应模型（camelCase JSON，docs/contracts/schemas/）。
///
/// 所有 `fromJson` 严格校验必填字段与类型、忽略未知字段；枚举遇到未知值
/// 映射为 `unknown`（前向兼容）。时间解析为 UTC [DateTime]。
library;

import 'package:zfvoice_client/features/control_plane/enums.dart';
import 'package:zfvoice_client/features/control_plane/json.dart';

/// 通用分页响应 `{items, nextCursor, hasMore}`（docs/API_CONTRACT.md §1.7）。
class Page<T> {
  const Page({required this.items, required this.nextCursor, required this.hasMore});

  final List<T> items;
  final String? nextCursor;
  final bool hasMore;

  factory Page.fromJson(
    Object? raw, {
    required T Function(Object? item) parseItem,
    String path = 'page',
  }) {
    final JsonMap json = expectJsonMap(raw, path);
    if (!json.containsKey('nextCursor')) {
      throw ContractFormatException('$path.nextCursor 缺失');
    }
    final List<Object?> rawItems = expectJsonList(json['items'], '$path.items');
    return Page<T>(
      items: <T>[
        for (int i = 0; i < rawItems.length; i += 1) parseItem(rawItems[i]),
      ],
      nextCursor: readNullableString(json, 'nextCursor', path: path),
      hasMore: readRequiredBool(json, 'hasMore', path: path),
    );
  }
}

class IceServer {
  const IceServer({required this.urls, this.username, this.credential});

  final List<String> urls;
  final String? username;
  final String? credential;

  factory IceServer.fromJson(Object? raw, {String path = 'iceServer'}) {
    final JsonMap json = expectJsonMap(raw, path);
    final List<String> urls = readRequiredStringList(json, 'urls', path: path);
    if (urls.isEmpty) {
      throw ContractFormatException('$path.urls 不能为空');
    }
    for (int i = 0; i < urls.length; i += 1) {
      if (!urls[i].startsWith('stun:') && !urls[i].startsWith('stuns:')) {
        throw ContractFormatException('$path.urls[$i] 只允许 STUN（v1 不使用 TURN）');
      }
    }
    return IceServer(
      urls: urls,
      username: readNullableString(json, 'username', path: path),
      credential: readNullableString(json, 'credential', path: path),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'urls': urls,
        if (username != null) 'username': username,
        if (credential != null) 'credential': credential,
      };
}

class User {
  const User({
    required this.userId,
    required this.username,
    required this.displayName,
    required this.avatarUrl,
    required this.accountStatus,
    required this.createdAt,
    required this.updatedAt,
  });

  final String userId;
  final String username;
  final String displayName;
  final String? avatarUrl;
  final AccountStatus accountStatus;
  final DateTime createdAt;
  final DateTime updatedAt;

  factory User.fromJson(Object? raw, {String path = 'user'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return User(
      userId: readRequiredUuid(json, 'userId', path: path),
      username: readRequiredString(json, 'username', path: path),
      displayName: readRequiredString(json, 'displayName', path: path),
      avatarUrl: readNullableString(json, 'avatarUrl', path: path),
      accountStatus: AccountStatus.fromWire(
        readRequiredString(json, 'accountStatus', path: path),
      ),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
      updatedAt: readRequiredDateTime(json, 'updatedAt', path: path),
    );
  }
}

class Session {
  const Session({
    required this.sessionId,
    required this.userId,
    required this.deviceLabel,
    required this.createdAt,
    required this.lastSeenAt,
    required this.expiresAt,
    required this.revokedAt,
  });

  final String sessionId;
  final String userId;
  final String? deviceLabel;
  final DateTime createdAt;
  final DateTime? lastSeenAt;
  final DateTime expiresAt;
  final DateTime? revokedAt;

  factory Session.fromJson(Object? raw, {String path = 'session'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return Session(
      sessionId: readRequiredUuid(json, 'sessionId', path: path),
      userId: readRequiredUuid(json, 'userId', path: path),
      deviceLabel: readNullableString(json, 'deviceLabel', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
      lastSeenAt: readNullableDateTime(json, 'lastSeenAt', path: path),
      expiresAt: readRequiredDateTime(json, 'expiresAt', path: path),
      revokedAt: readNullableDateTime(json, 'revokedAt', path: path),
    );
  }
}

class AuthResult {
  const AuthResult({
    required this.user,
    required this.session,
    required this.sessionToken,
  });

  final User user;
  final Session session;

  /// 明文 Session Token，仅在登录/注册/轮换响应中出现一次；不得写入日志。
  final String sessionToken;

  factory AuthResult.fromJson(Object? raw, {String path = 'auth'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return AuthResult(
      user: User.fromJson(json['user'], path: '$path.user'),
      session: Session.fromJson(json['session'], path: '$path.session'),
      sessionToken: readRequiredString(json, 'sessionToken', path: path),
    );
  }
}

class OAuthIdentity {
  const OAuthIdentity({
    required this.provider,
    required this.providerSubject,
    required this.userId,
    required this.linkedAt,
  });

  final OAuthProvider provider;
  final String providerSubject;
  final String userId;
  final DateTime linkedAt;

  factory OAuthIdentity.fromJson(Object? raw, {String path = 'oauthIdentity'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return OAuthIdentity(
      provider: OAuthProvider.fromWire(readRequiredString(json, 'provider', path: path)),
      providerSubject: readRequiredString(json, 'providerSubject', path: path),
      userId: readRequiredUuid(json, 'userId', path: path),
      linkedAt: readRequiredDateTime(json, 'linkedAt', path: path),
    );
  }
}

class OAuthStartResult {
  const OAuthStartResult({
    required this.authorizationUrl,
    required this.state,
    required this.expiresAt,
  });

  final String authorizationUrl;
  final String state;
  final DateTime expiresAt;

  factory OAuthStartResult.fromJson(Object? raw, {String path = 'oauthStart'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return OAuthStartResult(
      authorizationUrl: readRequiredString(json, 'authorizationUrl', path: path),
      state: readRequiredString(json, 'state', path: path),
      expiresAt: readRequiredDateTime(json, 'expiresAt', path: path),
    );
  }
}

class OAuthCallbackResult {
  const OAuthCallbackResult({
    required this.user,
    required this.session,
    required this.sessionToken,
    required this.requiresLinkConfirmation,
    required this.linkToken,
  });

  final User user;
  final Session session;
  final String sessionToken;
  final bool requiresLinkConfirmation;
  final String? linkToken;

  factory OAuthCallbackResult.fromJson(Object? raw, {String path = 'oauthCallback'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return OAuthCallbackResult(
      user: User.fromJson(json['user'], path: '$path.user'),
      session: Session.fromJson(json['session'], path: '$path.session'),
      sessionToken: readRequiredString(json, 'sessionToken', path: path),
      requiresLinkConfirmation:
          readRequiredBool(json, 'requiresLinkConfirmation', path: path),
      linkToken: readNullableString(json, 'linkToken', path: path),
    );
  }
}

/// `Server.limits` 与 `UpdateServerRequest.limits`。
class ServerLimits {
  const ServerLimits({
    required this.maxConcurrentUsers,
    required this.maxChannels,
    required this.maxLivestreams,
    this.maxUploadBytesPerUser,
    this.maxDownloadBytesPerUser,
  });

  final int maxConcurrentUsers;
  final int maxChannels;
  final int maxLivestreams;
  final int? maxUploadBytesPerUser;
  final int? maxDownloadBytesPerUser;

  factory ServerLimits.fromJson(Object? raw, {String path = 'limits'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return ServerLimits(
      maxConcurrentUsers: readRequiredInt(json, 'maxConcurrentUsers', path: path),
      maxChannels: readRequiredInt(json, 'maxChannels', path: path),
      maxLivestreams: readRequiredInt(json, 'maxLivestreams', path: path),
      maxUploadBytesPerUser: readNullableInt(json, 'maxUploadBytesPerUser', path: path),
      maxDownloadBytesPerUser:
          readNullableInt(json, 'maxDownloadBytesPerUser', path: path),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'maxConcurrentUsers': maxConcurrentUsers,
        'maxChannels': maxChannels,
        'maxLivestreams': maxLivestreams,
        if (maxUploadBytesPerUser != null) 'maxUploadBytesPerUser': maxUploadBytesPerUser,
        if (maxDownloadBytesPerUser != null)
          'maxDownloadBytesPerUser': maxDownloadBytesPerUser,
      };
}

class Server {
  const Server({
    required this.serverId,
    required this.ownerId,
    required this.name,
    required this.description,
    required this.region,
    required this.status,
    required this.discoveryVisible,
    required this.livekitUrl,
    required this.iceServers,
    required this.onlineUserCount,
    required this.limits,
    required this.lastHeartbeatAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String serverId;
  final String ownerId;
  final String name;
  final String? description;
  final String? region;
  final ServerStatus status;
  final bool discoveryVisible;
  final String livekitUrl;
  final List<IceServer> iceServers;
  final int onlineUserCount;
  final ServerLimits limits;
  final DateTime? lastHeartbeatAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  factory Server.fromJson(Object? raw, {String path = 'server'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return Server(
      serverId: readRequiredUuid(json, 'serverId', path: path),
      ownerId: readRequiredUuid(json, 'ownerId', path: path),
      name: readRequiredString(json, 'name', path: path),
      description: readNullableString(json, 'description', path: path),
      region: readNullableString(json, 'region', path: path),
      status: ServerStatus.fromWire(readRequiredString(json, 'status', path: path)),
      discoveryVisible: readRequiredBool(json, 'discoveryVisible', path: path),
      livekitUrl: readRequiredString(json, 'livekitUrl', path: path),
      iceServers: <IceServer>[
        for (final JsonMap item
            in readObjectList(json, 'iceServers', path: path))
          IceServer.fromJson(item, path: '$path.iceServers'),
      ],
      onlineUserCount: readOptionalInt(json, 'onlineUserCount', path: path),
      limits: ServerLimits.fromJson(json['limits'], path: '$path.limits'),
      lastHeartbeatAt: readNullableDateTime(json, 'lastHeartbeatAt', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
      updatedAt: readRequiredDateTime(json, 'updatedAt', path: path),
    );
  }
}

class ServerSummary {
  const ServerSummary({
    required this.serverId,
    required this.name,
    required this.description,
    required this.region,
    required this.status,
    required this.livekitUrl,
    required this.onlineUserCount,
    required this.lastHeartbeatAt,
  });

  final String serverId;
  final String name;
  final String? description;
  final String? region;
  final ServerStatus status;
  final String livekitUrl;
  final int onlineUserCount;
  final DateTime? lastHeartbeatAt;

  factory ServerSummary.fromJson(Object? raw, {String path = 'serverSummary'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return ServerSummary(
      serverId: readRequiredUuid(json, 'serverId', path: path),
      name: readRequiredString(json, 'name', path: path),
      description: readNullableString(json, 'description', path: path),
      region: readNullableString(json, 'region', path: path),
      status: ServerStatus.fromWire(readRequiredString(json, 'status', path: path)),
      livekitUrl: readRequiredString(json, 'livekitUrl', path: path),
      onlineUserCount: readRequiredInt(json, 'onlineUserCount', path: path),
      lastHeartbeatAt: readNullableDateTime(json, 'lastHeartbeatAt', path: path),
    );
  }
}

/// `GET /v1/servers/mine` 列表项：当前用户与某台服务器的归属关系。
class MyServer {
  const MyServer({required this.server, required this.role});

  final Server server;
  final ServerRole role;

  factory MyServer.fromJson(Object? raw, {String path = 'myServer'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return MyServer(
      server: Server.fromJson(json['server'], path: '$path.server'),
      role: ServerRole.fromWire(readRequiredString(json, 'role', path: path)),
    );
  }
}

class ServerEnrollmentResult {
  const ServerEnrollmentResult({
    required this.server,
    required this.enrollmentToken,
    required this.enrollmentExpiresAt,
  });

  final Server server;
  final String enrollmentToken;
  final DateTime enrollmentExpiresAt;

  factory ServerEnrollmentResult.fromJson(Object? raw,
      {String path = 'serverEnrollment'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return ServerEnrollmentResult(
      server: Server.fromJson(json['server'], path: '$path.server'),
      enrollmentToken: readRequiredString(json, 'enrollmentToken', path: path),
      enrollmentExpiresAt: readRequiredDateTime(json, 'enrollmentExpiresAt', path: path),
    );
  }
}

class ServerHostEnrollmentResult {
  const ServerHostEnrollmentResult({
    required this.serverId,
    required this.hostToken,
    required this.hostTokenExpiresAt,
    required this.livekitUrl,
    required this.iceServers,
  });

  final String serverId;
  final String hostToken;
  final DateTime hostTokenExpiresAt;
  final String livekitUrl;
  final List<IceServer> iceServers;

  factory ServerHostEnrollmentResult.fromJson(Object? raw,
      {String path = 'serverHostEnrollment'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return ServerHostEnrollmentResult(
      serverId: readRequiredUuid(json, 'serverId', path: path),
      hostToken: readRequiredString(json, 'hostToken', path: path),
      hostTokenExpiresAt: readRequiredDateTime(json, 'hostTokenExpiresAt', path: path),
      livekitUrl: readRequiredString(json, 'livekitUrl', path: path),
      iceServers: <IceServer>[
        for (final JsonMap item
            in readObjectList(json, 'iceServers', path: path))
          IceServer.fromJson(item, path: '$path.iceServers'),
      ],
    );
  }
}

class HostTokenRotationResult {
  const HostTokenRotationResult({
    required this.serverId,
    required this.hostToken,
    required this.hostTokenExpiresAt,
  });

  final String serverId;
  final String hostToken;
  final DateTime hostTokenExpiresAt;

  factory HostTokenRotationResult.fromJson(Object? raw,
      {String path = 'hostTokenRotation'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return HostTokenRotationResult(
      serverId: readRequiredUuid(json, 'serverId', path: path),
      hostToken: readRequiredString(json, 'hostToken', path: path),
      hostTokenExpiresAt: readRequiredDateTime(json, 'hostTokenExpiresAt', path: path),
    );
  }
}

class HeartbeatResult {
  const HeartbeatResult({
    required this.serverId,
    required this.status,
    required this.nextHeartbeatSeconds,
    required this.serverTime,
  });

  final String serverId;
  final String status;
  final int nextHeartbeatSeconds;
  final DateTime serverTime;

  factory HeartbeatResult.fromJson(Object? raw, {String path = 'heartbeat'}) {
    final JsonMap json = expectJsonMap(raw, path);
    final String status = readRequiredString(json, 'status', path: path);
    if (status != 'online') {
      throw ContractFormatException('$path.status 必须为 online');
    }
    return HeartbeatResult(
      serverId: readRequiredUuid(json, 'serverId', path: path),
      status: status,
      nextHeartbeatSeconds: readRequiredInt(json, 'nextHeartbeatSeconds', path: path),
      serverTime: readRequiredDateTime(json, 'serverTime', path: path),
    );
  }
}

class Channel {
  const Channel({
    required this.channelId,
    required this.serverId,
    required this.name,
    required this.topic,
    required this.visibility,
    required this.passwordRequired,
    required this.whitelistEnabled,
    required this.maxMembers,
    required this.createdBy,
    required this.createdAt,
    required this.updatedAt,
  });

  final String channelId;
  final String serverId;
  final String name;
  final String? topic;
  final ChannelVisibility visibility;
  final bool passwordRequired;
  final bool whitelistEnabled;
  final int? maxMembers;
  final String createdBy;
  final DateTime createdAt;
  final DateTime updatedAt;

  factory Channel.fromJson(Object? raw, {String path = 'channel'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return Channel(
      channelId: readRequiredUuid(json, 'channelId', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      name: readRequiredString(json, 'name', path: path),
      topic: readNullableString(json, 'topic', path: path),
      visibility:
          ChannelVisibility.fromWire(readRequiredString(json, 'visibility', path: path)),
      passwordRequired: readRequiredBool(json, 'passwordRequired', path: path),
      whitelistEnabled: readRequiredBool(json, 'whitelistEnabled', path: path),
      maxMembers: readNullableInt(json, 'maxMembers', path: path),
      createdBy: readRequiredUuid(json, 'createdBy', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
      updatedAt: readRequiredDateTime(json, 'updatedAt', path: path),
    );
  }
}

class Member {
  const Member({
    required this.serverId,
    required this.userId,
    required this.role,
    required this.nickname,
    required this.joinedAt,
    required this.mutedUntil,
    required this.bannedUntil,
  });

  final String serverId;
  final String userId;
  final ServerRole role;
  final String? nickname;
  final DateTime joinedAt;
  final DateTime? mutedUntil;
  final DateTime? bannedUntil;

  factory Member.fromJson(Object? raw, {String path = 'member'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return Member(
      serverId: readRequiredUuid(json, 'serverId', path: path),
      userId: readRequiredUuid(json, 'userId', path: path),
      role: ServerRole.fromWire(readRequiredString(json, 'role', path: path)),
      nickname: readNullableString(json, 'nickname', path: path),
      joinedAt: readRequiredDateTime(json, 'joinedAt', path: path),
      mutedUntil: readNullableDateTime(json, 'mutedUntil', path: path),
      bannedUntil: readNullableDateTime(json, 'bannedUntil', path: path),
    );
  }
}

class ChannelJoinResult {
  const ChannelJoinResult({
    required this.channelId,
    required this.serverId,
    required this.roomName,
    required this.joinedAt,
    required this.canPublish,
    required this.canSubscribe,
  });

  final String channelId;
  final String serverId;
  final String roomName;
  final DateTime joinedAt;
  final bool canPublish;
  final bool canSubscribe;

  factory ChannelJoinResult.fromJson(Object? raw, {String path = 'channelJoin'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return ChannelJoinResult(
      channelId: readRequiredUuid(json, 'channelId', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      roomName: readRequiredString(json, 'roomName', path: path),
      joinedAt: readRequiredDateTime(json, 'joinedAt', path: path),
      canPublish: readRequiredBool(json, 'canPublish', path: path),
      canSubscribe: readRequiredBool(json, 'canSubscribe', path: path),
    );
  }
}

class Whitelist {
  const Whitelist({required this.channelId, required this.userIds});

  final String channelId;
  final List<String> userIds;

  factory Whitelist.fromJson(Object? raw, {String path = 'whitelist'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return Whitelist(
      channelId: readRequiredUuid(json, 'channelId', path: path),
      userIds: readRequiredUuidList(json, 'userIds', path: path),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'channelId': channelId,
        'userIds': userIds,
      };
}

class ChatMessage {
  const ChatMessage({
    required this.messageId,
    required this.channelId,
    required this.serverId,
    required this.senderId,
    required this.senderDisplayName,
    required this.content,
    required this.attachmentIds,
    required this.createdAt,
    required this.editedAt,
    required this.deletedAt,
  });

  final String messageId;
  final String channelId;
  final String serverId;
  final String senderId;
  final String? senderDisplayName;
  final String content;
  final List<String> attachmentIds;
  final DateTime createdAt;
  final DateTime? editedAt;
  final DateTime? deletedAt;

  factory ChatMessage.fromJson(Object? raw, {String path = 'message'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return ChatMessage(
      messageId: readRequiredUuid(json, 'messageId', path: path),
      channelId: readRequiredUuid(json, 'channelId', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      senderId: readRequiredUuid(json, 'senderId', path: path),
      senderDisplayName: readNullableString(json, 'senderDisplayName', path: path),
      content: readRequiredString(json, 'content', path: path),
      attachmentIds: readRequiredUuidList(json, 'attachmentIds', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
      editedAt: readNullableDateTime(json, 'editedAt', path: path),
      deletedAt: readNullableDateTime(json, 'deletedAt', path: path),
    );
  }
}

class Attachment {
  const Attachment({
    required this.attachmentId,
    required this.serverId,
    required this.channelId,
    required this.uploaderId,
    required this.filename,
    required this.mimeType,
    required this.sizeBytes,
    required this.sha256Hex,
    required this.downloadUrl,
    required this.createdAt,
    required this.deletedAt,
  });

  final String attachmentId;
  final String serverId;
  final String channelId;
  final String uploaderId;
  final String filename;
  final String mimeType;
  final int sizeBytes;
  final String sha256Hex;
  final String? downloadUrl;
  final DateTime createdAt;
  final DateTime? deletedAt;

  factory Attachment.fromJson(Object? raw, {String path = 'attachment'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return Attachment(
      attachmentId: readRequiredUuid(json, 'attachmentId', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      channelId: readRequiredUuid(json, 'channelId', path: path),
      uploaderId: readRequiredUuid(json, 'uploaderId', path: path),
      filename: readRequiredString(json, 'filename', path: path),
      mimeType: readRequiredString(json, 'mimeType', path: path),
      sizeBytes: readRequiredInt(json, 'sizeBytes', path: path),
      sha256Hex: readRequiredString(json, 'sha256Hex', path: path),
      downloadUrl: readNullableString(json, 'downloadUrl', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
      deletedAt: readNullableDateTime(json, 'deletedAt', path: path),
    );
  }
}

class UploadAuthorization {
  const UploadAuthorization({
    required this.uploadToken,
    required this.uploadUrl,
    required this.serverId,
    required this.channelId,
    required this.userId,
    required this.maxBytes,
    required this.chunkSize,
    required this.expiresAt,
  });

  final String uploadToken;
  final String uploadUrl;
  final String serverId;
  final String channelId;
  final String userId;
  final int maxBytes;
  final int chunkSize;
  final DateTime expiresAt;

  factory UploadAuthorization.fromJson(Object? raw, {String path = 'uploadAuthorization'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return UploadAuthorization(
      uploadToken: readRequiredString(json, 'uploadToken', path: path),
      uploadUrl: readRequiredString(json, 'uploadUrl', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      channelId: readRequiredUuid(json, 'channelId', path: path),
      userId: readRequiredUuid(json, 'userId', path: path),
      maxBytes: readRequiredInt(json, 'maxBytes', path: path),
      chunkSize: readRequiredInt(json, 'chunkSize', path: path),
      expiresAt: readRequiredDateTime(json, 'expiresAt', path: path),
    );
  }
}

class UploadSession {
  const UploadSession({
    required this.uploadSessionId,
    required this.serverId,
    required this.channelId,
    required this.uploaderId,
    required this.status,
    required this.maxBytes,
    required this.chunkSize,
    required this.totalBytes,
    required this.uploadedBytes,
    required this.receivedChunkIndexes,
    required this.createdAt,
    required this.expiresAt,
  });

  final String uploadSessionId;
  final String serverId;
  final String channelId;
  final String uploaderId;
  final UploadSessionStatus status;
  final int maxBytes;
  final int chunkSize;
  final int? totalBytes;
  final int uploadedBytes;
  final List<int> receivedChunkIndexes;
  final DateTime createdAt;
  final DateTime expiresAt;

  factory UploadSession.fromJson(Object? raw, {String path = 'uploadSession'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return UploadSession(
      uploadSessionId: readRequiredUuid(json, 'uploadSessionId', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      channelId: readRequiredUuid(json, 'channelId', path: path),
      uploaderId: readRequiredUuid(json, 'uploaderId', path: path),
      status: UploadSessionStatus.fromWire(readRequiredString(json, 'status', path: path)),
      maxBytes: readRequiredInt(json, 'maxBytes', path: path),
      chunkSize: readRequiredInt(json, 'chunkSize', path: path),
      totalBytes: readNullableInt(json, 'totalBytes', path: path),
      uploadedBytes: readRequiredInt(json, 'uploadedBytes', path: path),
      receivedChunkIndexes: readRequiredIntList(json, 'receivedChunkIndexes', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
      expiresAt: readRequiredDateTime(json, 'expiresAt', path: path),
    );
  }
}

class UploadChunkResult {
  const UploadChunkResult({
    required this.chunkIndex,
    required this.chunkSizeBytes,
    required this.uploadedBytes,
  });

  final int chunkIndex;
  final int chunkSizeBytes;
  final int uploadedBytes;

  factory UploadChunkResult.fromJson(Object? raw, {String path = 'uploadChunk'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return UploadChunkResult(
      chunkIndex: readRequiredInt(json, 'chunkIndex', path: path),
      chunkSizeBytes: readRequiredInt(json, 'chunkSizeBytes', path: path),
      uploadedBytes: readRequiredInt(json, 'uploadedBytes', path: path),
    );
  }
}

class UploadCompleteResult {
  const UploadCompleteResult({
    required this.attachmentId,
    required this.sizeBytes,
    required this.sha256Hex,
    required this.mimeType,
    required this.filename,
    required this.committedAt,
  });

  final String attachmentId;
  final int sizeBytes;
  final String sha256Hex;
  final String mimeType;
  final String filename;
  final DateTime committedAt;

  factory UploadCompleteResult.fromJson(Object? raw, {String path = 'uploadComplete'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return UploadCompleteResult(
      attachmentId: readRequiredUuid(json, 'attachmentId', path: path),
      sizeBytes: readRequiredInt(json, 'sizeBytes', path: path),
      sha256Hex: readRequiredString(json, 'sha256Hex', path: path),
      mimeType: readRequiredString(json, 'mimeType', path: path),
      filename: readRequiredString(json, 'filename', path: path),
      committedAt: readRequiredDateTime(json, 'committedAt', path: path),
    );
  }
}

class LiveKitTokenResult {
  const LiveKitTokenResult({
    required this.token,
    required this.url,
    required this.roomName,
    required this.serverId,
    required this.channelId,
    required this.userId,
    required this.canPublish,
    required this.canSubscribe,
    required this.canPublishData,
    required this.canUpdateOwnMetadata,
    required this.expiresAt,
    required this.issuedAt,
    required this.iceServers,
  });

  final String token;
  final String url;
  final String roomName;
  final String serverId;
  final String channelId;
  final String userId;
  final bool canPublish;
  final bool canSubscribe;
  final bool canPublishData;
  final bool? canUpdateOwnMetadata;
  final DateTime expiresAt;
  final DateTime issuedAt;
  final List<IceServer> iceServers;

  factory LiveKitTokenResult.fromJson(Object? raw, {String path = 'livekitToken'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return LiveKitTokenResult(
      token: readRequiredString(json, 'token', path: path),
      url: readRequiredString(json, 'url', path: path),
      roomName: readRequiredString(json, 'roomName', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      channelId: readRequiredUuid(json, 'channelId', path: path),
      userId: readRequiredUuid(json, 'userId', path: path),
      canPublish: readRequiredBool(json, 'canPublish', path: path),
      canSubscribe: readRequiredBool(json, 'canSubscribe', path: path),
      canPublishData: readRequiredBool(json, 'canPublishData', path: path),
      canUpdateOwnMetadata: readNullableBool(json, 'canUpdateOwnMetadata', path: path),
      expiresAt: readRequiredDateTime(json, 'expiresAt', path: path),
      issuedAt: readRequiredDateTime(json, 'issuedAt', path: path),
      iceServers: <IceServer>[
        for (final JsonMap item
            in readObjectList(json, 'iceServers', path: path))
          IceServer.fromJson(item, path: '$path.iceServers'),
      ],
    );
  }
}

class Livestream {
  const Livestream({
    required this.livestreamId,
    required this.serverId,
    required this.serverName,
    required this.channelId,
    required this.title,
    required this.coverUrl,
    required this.viewerCount,
    required this.state,
    required this.startedAt,
    required this.endedAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String livestreamId;
  final String serverId;
  final String serverName;
  final String channelId;
  final String title;
  final String? coverUrl;
  final int viewerCount;
  final LivestreamState state;
  final DateTime? startedAt;
  final DateTime? endedAt;
  final DateTime createdAt;
  final DateTime updatedAt;

  factory Livestream.fromJson(Object? raw, {String path = 'livestream'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return Livestream(
      livestreamId: readRequiredUuid(json, 'livestreamId', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      serverName: readRequiredString(json, 'serverName', path: path),
      channelId: readRequiredUuid(json, 'channelId', path: path),
      title: readRequiredString(json, 'title', path: path),
      coverUrl: readNullableString(json, 'coverUrl', path: path),
      viewerCount: readRequiredInt(json, 'viewerCount', path: path),
      state: LivestreamState.fromWire(readRequiredString(json, 'state', path: path)),
      startedAt: readNullableDateTime(json, 'startedAt', path: path),
      endedAt: readNullableDateTime(json, 'endedAt', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
      updatedAt: readRequiredDateTime(json, 'updatedAt', path: path),
    );
  }
}

class LivestreamRequest {
  const LivestreamRequest({
    required this.requestId,
    required this.serverId,
    required this.channelId,
    required this.applicantId,
    required this.title,
    required this.coverUrl,
    required this.status,
    required this.reviewedBy,
    required this.reviewedAt,
    required this.reason,
    required this.createdAt,
  });

  final String requestId;
  final String serverId;
  final String channelId;
  final String applicantId;
  final String title;
  final String? coverUrl;
  final LivestreamRequestStatus status;
  final String? reviewedBy;
  final DateTime? reviewedAt;
  final String? reason;
  final DateTime createdAt;

  factory LivestreamRequest.fromJson(Object? raw, {String path = 'livestreamRequest'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return LivestreamRequest(
      requestId: readRequiredUuid(json, 'requestId', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      channelId: readRequiredUuid(json, 'channelId', path: path),
      applicantId: readRequiredUuid(json, 'applicantId', path: path),
      title: readRequiredString(json, 'title', path: path),
      coverUrl: readNullableString(json, 'coverUrl', path: path),
      status: LivestreamRequestStatus.fromWire(
        readRequiredString(json, 'status', path: path),
      ),
      reviewedBy: readNullableUuid(json, 'reviewedBy', path: path),
      reviewedAt: readNullableDateTime(json, 'reviewedAt', path: path),
      reason: readNullableString(json, 'reason', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
    );
  }
}

class LivestreamHeartbeatResult {
  const LivestreamHeartbeatResult({
    required this.livestreamId,
    required this.viewerCount,
    required this.nextHeartbeatSeconds,
    required this.serverTime,
  });

  final String livestreamId;
  final int viewerCount;
  final int nextHeartbeatSeconds;
  final DateTime serverTime;

  factory LivestreamHeartbeatResult.fromJson(Object? raw,
      {String path = 'livestreamHeartbeat'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return LivestreamHeartbeatResult(
      livestreamId: readRequiredUuid(json, 'livestreamId', path: path),
      viewerCount: readRequiredInt(json, 'viewerCount', path: path),
      nextHeartbeatSeconds: readRequiredInt(json, 'nextHeartbeatSeconds', path: path),
      serverTime: readRequiredDateTime(json, 'serverTime', path: path),
    );
  }
}

class LivestreamDecisionResult {
  const LivestreamDecisionResult({required this.request, required this.livestream});

  final LivestreamRequest request;
  final Livestream? livestream;

  factory LivestreamDecisionResult.fromJson(Object? raw,
      {String path = 'livestreamDecision'}) {
    final JsonMap json = expectJsonMap(raw, path);
    final JsonMap? liveRaw = readNullableObject(json, 'livestream', path: path);
    return LivestreamDecisionResult(
      request: LivestreamRequest.fromJson(json['request'], path: '$path.request'),
      livestream: liveRaw == null
          ? null
          : Livestream.fromJson(liveRaw, path: '$path.livestream'),
    );
  }
}

class LivestreamReport {
  const LivestreamReport({
    required this.reportId,
    required this.livestreamId,
    required this.reporterId,
    required this.reason,
    required this.status,
    required this.createdAt,
  });

  final String reportId;
  final String livestreamId;
  final String reporterId;
  final String reason;
  final LivestreamReportStatus? status;
  final DateTime createdAt;

  factory LivestreamReport.fromJson(Object? raw, {String path = 'livestreamReport'}) {
    final JsonMap json = expectJsonMap(raw, path);
    final String? rawStatus = readNullableString(json, 'status', path: path);
    return LivestreamReport(
      reportId: readRequiredUuid(json, 'reportId', path: path),
      livestreamId: readRequiredUuid(json, 'livestreamId', path: path),
      reporterId: readRequiredUuid(json, 'reporterId', path: path),
      reason: readRequiredString(json, 'reason', path: path),
      status: rawStatus == null ? null : LivestreamReportStatus.fromWire(rawStatus),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
    );
  }
}

class ModerationRecord {
  const ModerationRecord({
    required this.recordId,
    required this.serverId,
    required this.userId,
    required this.action,
    required this.reason,
    required this.expiresAt,
    required this.createdBy,
    required this.createdAt,
  });

  final String recordId;
  final String serverId;
  final String userId;
  final ModerationAction action;
  final String? reason;
  final DateTime? expiresAt;
  final String createdBy;
  final DateTime createdAt;

  factory ModerationRecord.fromJson(Object? raw, {String path = 'moderation'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return ModerationRecord(
      recordId: readRequiredUuid(json, 'recordId', path: path),
      serverId: readRequiredUuid(json, 'serverId', path: path),
      userId: readRequiredUuid(json, 'userId', path: path),
      action: ModerationAction.fromWire(readRequiredString(json, 'action', path: path)),
      reason: readNullableString(json, 'reason', path: path),
      expiresAt: readNullableDateTime(json, 'expiresAt', path: path),
      createdBy: readRequiredUuid(json, 'createdBy', path: path),
      createdAt: readRequiredDateTime(json, 'createdAt', path: path),
    );
  }
}

class UserProfile {
  const UserProfile({
    required this.userId,
    required this.displayName,
    required this.avatarUrl,
    required this.bio,
    required this.statusMessage,
    required this.version,
    required this.updatedAt,
  });

  final String userId;
  final String displayName;
  final String? avatarUrl;
  final String? bio;
  final String? statusMessage;
  final int version;
  final DateTime updatedAt;

  factory UserProfile.fromJson(Object? raw, {String path = 'profile'}) {
    final JsonMap json = expectJsonMap(raw, path);
    return UserProfile(
      userId: readRequiredUuid(json, 'userId', path: path),
      displayName: readRequiredString(json, 'displayName', path: path),
      avatarUrl: readNullableString(json, 'avatarUrl', path: path),
      bio: readNullableString(json, 'bio', path: path),
      statusMessage: readNullableString(json, 'statusMessage', path: path),
      version: readRequiredInt(json, 'version', path: path),
      updatedAt: readRequiredDateTime(json, 'updatedAt', path: path),
    );
  }
}
