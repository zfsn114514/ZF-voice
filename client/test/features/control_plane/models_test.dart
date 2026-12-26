import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/control_plane/enums.dart';
import 'package:zfvoice_client/features/control_plane/json.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';

import 'test_support.dart';

void main() {
  group('docs/contracts/examples 全部响应示例可被严格解析', () {
    test('账户、会话与 OAuth', () {
      final User user = User.fromJson(loadExampleJson('user'));
      expect(user.userId, '019a0000-0000-7000-8000-000000000001');
      expect(user.username, 'alice_01');
      expect(user.accountStatus, AccountStatus.active);
      expect(user.createdAt, DateTime.utc(2026, 12, 25, 8));

      final Session session = Session.fromJson(loadExampleJson('session'));
      expect(session.sessionId, '019a0000-0000-7000-8000-000000000002');
      expect(session.deviceLabel, 'Windows Desktop');
      expect(session.expiresAt, DateTime.utc(2035, 1, 1, 0));
      expect(session.revokedAt, isNull);

      final AuthResult auth = AuthResult.fromJson(loadExampleJson('auth'));
      expect(auth.user.userId, user.userId);
      expect(auth.session.userId, user.userId);
      expect(auth.sessionToken, 'opaque-session-token-example-0123456789abcdef');

      final OAuthIdentity identity = OAuthIdentity.fromJson(loadExampleJson('oauth'));
      expect(identity.provider, OAuthProvider.github);
      expect(identity.providerSubject, '12345678');

      final OAuthStartResult start = OAuthStartResult.fromJson(loadExampleJson('oauthStart'));
      expect(start.authorizationUrl, startsWith('https://github.com/login/oauth/authorize'));
      expect(start.state.length, 32);
      expect(start.expiresAt, DateTime.utc(2026, 12, 25, 8, 10));

      final OAuthCallbackResult callback =
          OAuthCallbackResult.fromJson(loadExampleJson('oauthCallback'));
      expect(callback.user.userId, user.userId);
      expect(callback.sessionToken, isNotEmpty);
      expect(callback.requiresLinkConfirmation, isFalse);
      expect(callback.linkToken, isNull);
    });

    test('服务器、心跳与分页', () {
      final Server server = Server.fromJson(loadExampleJson('server'));
      expect(server.serverId, '019a0000-0000-7000-8000-000000000003');
      expect(server.ownerId, '019a0000-0000-7000-8000-000000000001');
      expect(server.status, ServerStatus.online);
      expect(server.discoveryVisible, isTrue);
      expect(server.livekitUrl, 'wss://voice.example.com');
      expect(server.iceServers.single.urls, <String>['stun:stun.example.com:3478']);
      expect(server.onlineUserCount, 3);
      expect(server.limits.maxConcurrentUsers, 100);
      expect(server.limits.maxChannels, 20);
      expect(server.limits.maxLivestreams, 5);
      expect(server.limits.maxUploadBytesPerUser, 5000000000);
      expect(server.limits.maxDownloadBytesPerUser, isNull);
      expect(server.lastHeartbeatAt, DateTime.utc(2026, 12, 25, 8, 5));

      final ServerSummary summary = ServerSummary.fromJson(loadExampleJson('serverSummary'));
      expect(summary.serverId, server.serverId);
      expect(summary.onlineUserCount, 3);

      final Page<ServerSummary> page = Page<ServerSummary>.fromJson(
        loadExampleJson('page'),
        parseItem: (Object? item) => ServerSummary.fromJson(item),
      );
      expect(page.items.single.name, "Alice's Voice Server");
      expect(page.nextCursor, isA<String>());
      expect(page.hasMore, isFalse);

      final Page<MyServer> mine = Page<MyServer>.fromJson(
        loadExampleJson('myServers'),
        parseItem: (Object? item) => MyServer.fromJson(item),
      );
      expect(mine.items.single.server.serverId, '019a0000-0000-7000-8000-000000000003');
      expect(mine.items.single.server.status, ServerStatus.offline);
      expect(mine.items.single.server.discoveryVisible, isFalse);
      expect(mine.items.single.role, ServerRole.owner);
      expect(mine.hasMore, isFalse);

      final ServerEnrollmentResult enrollment =
          ServerEnrollmentResult.fromJson(loadExampleJson('serverEnrollment'));
      expect(enrollment.server.serverId, server.serverId);
      expect(enrollment.enrollmentToken, isNotEmpty);
      expect(enrollment.enrollmentExpiresAt, DateTime.utc(2026, 12, 25, 8, 15));

      final ServerHostEnrollmentResult enrolled =
          ServerHostEnrollmentResult.fromJson(loadExampleJson('serverHostEnrollment'));
      expect(enrolled.serverId, server.serverId);
      expect(enrolled.hostToken, isNotEmpty);
      expect(enrolled.iceServers, hasLength(1));

      final HostTokenRotationResult rotation =
          HostTokenRotationResult.fromJson(loadExampleJson('hostTokenRotation'));
      expect(rotation.serverId, server.serverId);
      expect(rotation.hostTokenExpiresAt, DateTime.utc(2026, 12, 25, 9));

      final HeartbeatResult heartbeat =
          HeartbeatResult.fromJson(loadExampleJson('heartbeatResult'));
      expect(heartbeat.status, 'online');
      expect(heartbeat.nextHeartbeatSeconds, 30);
    });

    test('频道、成员与白名单', () {
      final Channel channel = Channel.fromJson(loadExampleJson('channel'));
      expect(channel.channelId, '019a0000-0000-7000-8000-000000000004');
      expect(channel.visibility, ChannelVisibility.public);
      expect(channel.passwordRequired, isFalse);
      expect(channel.maxMembers, 50);
      expect(channel.createdBy, '019a0000-0000-7000-8000-000000000001');

      final Member member = Member.fromJson(loadExampleJson('member'));
      expect(member.role, ServerRole.owner);
      expect(member.nickname, 'Alice');
      expect(member.mutedUntil, isNull);
      expect(member.bannedUntil, isNull);

      final ChannelJoinResult join = ChannelJoinResult.fromJson(loadExampleJson('channelJoin'));
      expect(join.channelId, channel.channelId);
      expect(join.serverId, channel.serverId);
      expect(join.canPublish, isTrue);
      expect(join.canSubscribe, isTrue);
      expect(join.roomName, contains(channel.channelId));

      final Whitelist whitelist = Whitelist.fromJson(loadExampleJson('whitelist'));
      expect(whitelist.channelId, channel.channelId);
      expect(whitelist.userIds, hasLength(2));
      expect(whitelist.toJson(), loadExampleJson('whitelist'));
    });

    test('消息、附件与上传会话', () {
      final ChatMessage message = ChatMessage.fromJson(loadExampleJson('message'));
      expect(message.messageId, '019a0000-0000-7000-8000-000000000005');
      expect(message.content, 'Hello from Windows!');
      expect(message.attachmentIds, isEmpty);
      expect(message.editedAt, isNull);
      expect(message.deletedAt, isNull);

      final Attachment attachment = Attachment.fromJson(loadExampleJson('attachment'));
      expect(attachment.attachmentId, '019a0000-0000-7000-8000-000000000006');
      expect(attachment.sizeBytes, 5000000000);
      expect(attachment.mimeType, 'application/pdf');
      expect(attachment.deletedAt, isNull);
      expect(attachment.sha256Hex.length, 64);

      final UploadAuthorization authorization =
          UploadAuthorization.fromJson(loadExampleJson('uploadAuthorization'));
      expect(authorization.uploadUrl, 'https://voice.example.com/v1/host/uploads');
      expect(authorization.maxBytes, 5000000000);
      expect(authorization.chunkSize, 8388608);
      expect(authorization.expiresAt, DateTime.utc(2026, 12, 25, 9));

      final UploadSession session = UploadSession.fromJson(loadExampleJson('uploadSession'));
      expect(session.status, UploadSessionStatus.active);
      expect(session.chunkSize, 8388608);
      expect(session.totalBytes, 5000000000);
      expect(session.uploadedBytes, 16777216);
      expect(session.receivedChunkIndexes, <int>[0, 1]);

      final UploadChunkResult chunk =
          UploadChunkResult.fromJson(loadExampleJson('uploadChunkResult'));
      expect(chunk.chunkIndex, 1);
      expect(chunk.chunkSizeBytes, 8388608);
      expect(chunk.uploadedBytes, 16777216);

      final UploadCompleteResult complete =
          UploadCompleteResult.fromJson(loadExampleJson('uploadCompleteResult'));
      expect(complete.attachmentId, attachment.attachmentId);
      expect(complete.committedAt, DateTime.utc(2026, 12, 25, 8, 30));
    });

    test('LiveKit、直播与审核/资料', () {
      final LiveKitTokenResult token = LiveKitTokenResult.fromJson(loadExampleJson('livekitToken'));
      expect(token.url, 'wss://voice.example.com');
      expect(token.canPublish, isTrue);
      expect(token.canUpdateOwnMetadata, isTrue);
      expect(token.iceServers.single.urls.single, startsWith('stun:'));
      expect(token.expiresAt, DateTime.utc(2026, 12, 25, 8, 10));

      final Livestream livestream = Livestream.fromJson(loadExampleJson('livestream'));
      expect(livestream.livestreamId, '019a0000-0000-7000-8000-000000000008');
      expect(livestream.state, LivestreamState.live);
      expect(livestream.viewerCount, 12);
      expect(livestream.endedAt, isNull);

      final LivestreamRequest request =
          LivestreamRequest.fromJson(loadExampleJson('livestreamRequest'));
      expect(request.status, LivestreamRequestStatus.pending);
      expect(request.reviewedBy, isNull);
      expect(request.reviewedAt, isNull);

      final LivestreamDecisionResult decision =
          LivestreamDecisionResult.fromJson(loadExampleJson('livestreamDecision'));
      expect(decision.request.requestId, request.requestId);
      expect(decision.livestream?.livestreamId, livestream.livestreamId);

      final LivestreamHeartbeatResult heartbeat =
          LivestreamHeartbeatResult.fromJson(loadExampleJson('livestreamHeartbeatResult'));
      expect(heartbeat.livestreamId, livestream.livestreamId);
      expect(heartbeat.viewerCount, 12);
      expect(heartbeat.nextHeartbeatSeconds, 15);

      final LivestreamReport report = LivestreamReport.fromJson(loadExampleJson('livestreamReport'));
      expect(report.reportId, '019a0000-0000-7000-8000-000000000011');
      expect(report.status, LivestreamReportStatus.pending);

      final ModerationRecord moderation = ModerationRecord.fromJson(loadExampleJson('moderation'));
      expect(moderation.action, ModerationAction.mute);
      expect(moderation.reason, 'spam');
      expect(moderation.expiresAt, DateTime.utc(2026, 12, 25, 9));

      final UserProfile profile = UserProfile.fromJson(loadExampleJson('profile'));
      expect(profile.userId, '019a0000-0000-7000-8000-000000000001');
      expect(profile.version, 3);
      expect(profile.bio, 'Voice community owner');
      expect(profile.statusMessage, 'Online');
    });
  });

  group('前向兼容与严格校验', () {
    test('忽略未知字段与未知枚举值', () {
      final Map<String, Object?> raw = <String, Object?>{
        ...loadExampleJson('user'),
        'futureField': <String, Object?>{'nested': true},
        'accountStatus': 'frozen',
      };
      final User user = User.fromJson(raw);
      expect(user.accountStatus, AccountStatus.unknown);
      expect(user.username, 'alice_01');

      final Server server = Server.fromJson(<String, Object?>{
        ...loadExampleJson('server'),
        'status': 'maintenance',
        'newLimit': 42,
        'iceServers': <Object?>[
          <String, Object?>{'urls': <String>['stuns:stun.example.com:5349'], 'extra': 'x'},
        ],
      });
      expect(server.status, ServerStatus.unknown);
      expect(server.iceServers.single.urls.single, 'stuns:stun.example.com:5349');

      final Member member = Member.fromJson(<String, Object?>{
        ...loadExampleJson('member'),
        'role': 'moderator',
      });
      expect(member.role, ServerRole.unknown);

      final UploadSession session = UploadSession.fromJson(<String, Object?>{
        ...loadExampleJson('uploadSession'),
        'status': 'paused',
      });
      expect(session.status, UploadSessionStatus.unknown);

      final LivestreamReport report = LivestreamReport.fromJson(<String, Object?>{
        ...loadExampleJson('livestreamReport'),
        'status': null,
      });
      expect(report.status, isNull);
    });

    test('缺失必填字段或类型不符抛出 ContractFormatException(invalid_response)', () {
      final Map<String, Object?> missingUserId = <String, Object?>{
        ...loadExampleJson('user'),
      }..remove('userId');
      expect(
        () => User.fromJson(missingUserId),
        throwsA(isA<ContractFormatException>()
            .having((ContractFormatException e) => e.code, 'code', 'invalid_response')
            .having((ContractFormatException e) => e.message, 'message', contains('userId'))),
      );

      expect(
        () => User.fromJson(<String, Object?>{
          ...loadExampleJson('user'),
          'userId': '019a0000-0000-4000-8000-000000000001',
        }),
        throwsA(isA<ContractFormatException>()),
      );
      expect(
        () => User.fromJson(<String, Object?>{
          ...loadExampleJson('user'),
          'createdAt': '2026-12-25T08:00:00+08:00',
        }),
        throwsA(isA<ContractFormatException>()),
      );
      expect(
        () => User.fromJson(<String, Object?>{...loadExampleJson('user'), 'displayName': 7}),
        throwsA(isA<ContractFormatException>()),
      );
      expect(() => User.fromJson(<Object?>[]), throwsA(isA<ContractFormatException>()));
      expect(
        () => Page<ServerSummary>.fromJson(
          <String, Object?>{'items': <Object?>[], 'hasMore': false},
          parseItem: (Object? item) => ServerSummary.fromJson(item),
        ),
        throwsA(isA<ContractFormatException>()),
      );
      expect(
        () => MyServer.fromJson(<String, Object?>{
          'server': loadExampleJson('server'),
        }),
        throwsA(isA<ContractFormatException>()
            .having((ContractFormatException e) => e.code, 'code', 'invalid_response')
            .having((ContractFormatException e) => e.message, 'message', contains('role'))),
      );
    });

    test('IceServer 仅允许 STUN（v1 不使用 TURN）且 urls 非空', () {
      expect(
        () => IceServer.fromJson(<String, Object?>{
          'urls': <String>['turn:turn.example.com:3478'],
        }),
        throwsA(isA<ContractFormatException>()),
      );
      expect(
        () => IceServer.fromJson(<String, Object?>{'urls': <String>[]}),
        throwsA(isA<ContractFormatException>()),
      );
      expect(
        () => IceServer.fromJson(<String, Object?>{
          'urls': <String>['stun:stun.example.com:3478'],
          'username': 'u',
          'credential': 'c',
        }),
        returnsNormally,
      );
    });

    test('心跳结果只接受 online 状态', () {
      expect(
        () => HeartbeatResult.fromJson(<String, Object?>{
          ...loadExampleJson('heartbeatResult'),
          'status': 'offline',
        }),
        throwsA(isA<ContractFormatException>()),
      );
    });

    test('LivestreamDecisionResult 允许 livestream 为 null', () {
      final LivestreamDecisionResult result = LivestreamDecisionResult.fromJson(<String, Object?>{
        ...loadExampleJson('livestreamDecision'),
        'livestream': null,
      });
      expect(result.livestream, isNull);
      expect(result.request.requestId, isNotEmpty);
    });

    test('ContractFormatException 是脱敏 AppError', () {
      const ContractFormatException error = ContractFormatException('value.x 缺失');
      expect(error, isA<AppError>());
      expect(error.code, 'invalid_response');
      expect(error.safeMessage, 'value.x 缺失');
    });
  });
}
