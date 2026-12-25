import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/enums.dart';
import 'package:zfvoice_client/features/control_plane/json.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';
import 'package:zfvoice_client/features/control_plane/uuid_v7.dart';

import 'test_support.dart';

void main() {
  group('合同常量与 docs/contracts 机器可读契约一致', () {
    test('conventions.json 的协议版本、分页与上限', () {
      final JsonMap conventions = expectJsonMap(loadContractJson('conventions.json'), 'conventions');
      expect(Contract.protocolVersion, '${conventions['protocolVersion']}');
      expect(conventions['versionPrefix'], '/v1');

      final JsonMap pagination = expectJsonMap(conventions['pagination'], 'pagination');
      expect(Contract.defaultPageLimit, pagination['defaultLimit']);
      expect(Contract.maxPageLimit, pagination['maxLimit']);
      expect(Contract.minPageLimit, 1);

      final JsonMap limits = expectJsonMap(conventions['limits'], 'limits');
      expect(Contract.maxAttachmentBytes, limits['maxAttachmentBytes']);
      expect(Contract.defaultChunkBytes, limits['defaultChunkBytes']);
      expect(Contract.minChunkBytes, limits['minChunkBytes']);
      expect(Contract.maxChunkBytes, limits['maxChunkBytes']);
      expect(Contract.maxMessageLength, limits['maxMessageChars']);
      expect(Contract.defaultLiveKitTokenTtlSeconds, limits['livekitTokenTtlSeconds']);
      expect(Contract.maxLiveKitTokenTtlSeconds, limits['livekitTokenMaxTtlSeconds']);
      expect(Contract.idempotencyTtlSeconds, limits['idempotencyTtlSeconds']);
      expect(Contract.maxAttachmentBytes, 5000000000);
      expect(Contract.defaultChunkBytes, 8388608);
      expect(Contract.maxChunkIndex, 596);
      // 5 GB / 8 MiB 向上取整为 597 块（索引 0..596）。
      expect((Contract.maxAttachmentBytes + Contract.defaultChunkBytes - 1) ~/ Contract.defaultChunkBytes, 597);
    });

    test('error-codes.json 的 23 个规范错误码', () {
      final JsonMap root = expectJsonMap(loadContractJson('error-codes.json'), 'error-codes');
      final List<Object?> codes = expectJsonList(root['codes'], 'codes');
      final Set<String> expected = <String>{
        for (final Object? item in codes) readRequiredString(expectJsonMap(item, 'code'), 'code'),
      };
      expect(expected.length, 23);
      expect(ContractErrorCodes.all, expected);
      for (final String code in expected) {
        expect(ContractErrorCodes.isKnown(code), isTrue, reason: code);
      }
      expect(ContractErrorCodes.isKnown(ContractErrorCodes.networkError), isFalse);
      expect(ContractErrorCodes.isKnown(ContractErrorCodes.invalidResponse), isFalse);
      expect(ContractErrorCodes.isKnown(ContractErrorCodes.ioError), isFalse);
    });

    test('头部名与 conventions.json 一致', () {
      final JsonMap conventions = expectJsonMap(loadContractJson('conventions.json'), 'conventions');
      final JsonMap headers = expectJsonMap(conventions['headers'], 'headers');
      expect(ContractHeaders.authorization, headers['authorization']);
      expect(ContractHeaders.requestId, headers['requestId']);
      expect(ContractHeaders.idempotencyKey, headers['idempotencyKey']);
      expect(ContractHeaders.protocolVersion, headers['protocolVersion']);
      expect(ContractHeaders.protocolVersionMin, headers['protocolVersionMin']);
      expect(ContractHeaders.protocolVersionMax, headers['protocolVersionMax']);
      expect(ContractHeaders.rateLimitLimit, headers['rateLimitLimit']);
      expect(ContractHeaders.rateLimitRemaining, headers['rateLimitRemaining']);
      expect(ContractHeaders.rateLimitReset, headers['rateLimitReset']);
      expect(ContractHeaders.retryAfter, headers['retryAfter']);
      expect(ContractHeaders.chunkSha256, headers['chunkSha256']);
    });
  });

  group('格式校验', () {
    test('UUIDv7 正则', () {
      expect(isUuidV7('019a0000-0000-7000-8000-000000000001'), isTrue);
      expect(isUuidV7('019A0000-0000-7000-8000-000000000001'), isFalse);
      // 版本位不是 7
      expect(isUuidV7('019a0000-0000-4000-8000-000000000001'), isFalse);
      // 变体位不是 10xx
      expect(isUuidV7('019a0000-0000-7000-c000-000000000001'), isFalse);
      expect(isUuidV7('not-a-uuid'), isFalse);
    });

    test('RFC3339 UTC 格式化与解析', () {
      expect(formatRfc3339Utc(DateTime.utc(2026, 12, 25, 8, 5, 0)), '2026-12-25T08:05:00Z');
      expect(formatRfc3339Utc(DateTime.utc(2026, 12, 25, 8, 5, 0, 123)), '2026-12-25T08:05:00.123Z');
      expect(
        formatRfc3339Utc(DateTime.utc(2026, 12, 25, 8, 5, 0, 123, 456)),
        '2026-12-25T08:05:00.123456Z',
      );
      // 非 UTC 输入统一转成 Z 结尾。
      expect(formatRfc3339Utc(DateTime.parse('2026-12-25T16:05:00+08:00')), '2026-12-25T08:05:00Z');
      expect(isRfc3339Utc('2026-12-25T08:05:00Z'), isTrue);
      expect(isRfc3339Utc('2026-12-25T08:05:00.000000000Z'), isTrue);
      expect(isRfc3339Utc('2026-12-25 08:05:00Z'), isFalse);
      expect(isRfc3339Utc('2026-12-25T08:05:00+08:00'), isFalse);
      expect(isRfc3339Utc('2026-12-25T08:05:00.1234567890Z'), isFalse);

      expect(tryParseRfc3339Utc('2026-12-25T08:05:00Z'), DateTime.utc(2026, 12, 25, 8, 5));
      expect(tryParseRfc3339Utc('2026-12-25T08:05:00.000000000Z'), DateTime.utc(2026, 12, 25, 8, 5));
      expect(tryParseRfc3339Utc('2026-12-25T08:05:00.123Z'), DateTime.utc(2026, 12, 25, 8, 5, 0, 123));
      expect(tryParseRfc3339Utc('2026-12-25T08:05:00+08:00'), isNull);
      expect(tryParseRfc3339Utc('not a time'), isNull);
      expect(formatRfc3339Utc(DateTime.utc(2026, 1, 2, 3, 4, 5, 6)), '2026-01-02T03:04:05.006Z');
    });

    test('SHA-256 / MIME / URL 格式', () {
      expect(isSha256Hex('a' * 64), isTrue);
      expect(isSha256Hex('A' * 64), isFalse);
      expect(isSha256Hex('a' * 63), isFalse);
      expect(isMimeType('application/pdf'), isTrue);
      expect(isMimeType('image/svg+xml'), isTrue);
      expect(isMimeType('audio/x-wav'), isTrue);
      expect(isMimeType('Application/PDF'), isFalse);
      expect(isMimeType('text'), isFalse);
      expect(isHttpsUrl('https://voice.example.com/path'), isTrue);
      expect(isHttpsUrl('http://voice.example.com'), isFalse);
      expect(isHttpsUrl('wss://voice.example.com'), isFalse);
      expect(isHttpsUrl('https://'), isFalse);
      expect(isWssUrl('wss://voice.example.com'), isTrue);
      expect(isWssUrl('https://voice.example.com'), isFalse);
    });
  });

  group('UUIDv7 生成器', () {
    test('嵌入毫秒时间戳、版本位 7 与变体位 10', () {
      final DateTime now = DateTime.utc(2026, 12, 25, 8, 5, 0, 123);
      final String id = generateUuidV7(now: now, random: Random(7));
      expect(isUuidV7(id), isTrue);
      expect(id, generateUuidV7(now: now, random: Random(7)));

      final String compact = id.replaceAll('-', '');
      expect(compact.length, 32);
      expect(int.parse(compact.substring(0, 12), radix: 16), now.millisecondsSinceEpoch);
      expect(compact[12], '7');
      expect('89ab'.contains(compact[16]), isTrue);
    });

    test('默认参数生成的小写 UUIDv7 互不重复', () {
      final Set<String> ids = <String>{};
      for (int i = 0; i < 300; i += 1) {
        final String id = generateUuidV7();
        expect(isUuidV7(id), isTrue);
        expect(id, id.toLowerCase());
        ids.add(id);
      }
      expect(ids.length, 300);
    });
  });

  group('请求体序列化与契约示例一致', () {
    test('认证与账户请求', () {
      expect(
        const LoginRequest(username: 'alice_01', password: 'example-strong-password').toJson(),
        loadExampleJson('reqLogin'),
      );
      expect(
        const ChangePasswordRequest(
          currentPassword: 'example-strong-password',
          newPassword: 'another-strong-password',
        ).toJson(),
        loadExampleJson('reqChangePassword'),
      );
      final Map<String, Object?> register = const RegisterRequest(
        username: 'alice_01',
        displayName: 'Alice',
        password: 'example-strong-password',
      ).toJson();
      expect(register, <String, Object?>{
        'username': 'alice_01',
        'displayName': 'Alice',
        'password': 'example-strong-password',
      });
      final Map<String, Object?> withInvite = const RegisterRequest(
        username: 'alice_01',
        displayName: 'Alice',
        password: 'example-strong-password',
        invitationCode: 'invite-code',
      ).toJson();
      expect(withInvite['invitationCode'], 'invite-code');
    });

    test('OAuth 请求', () {
      expect(
        const OAuthStartRequest(redirectUri: 'https://app.example.com/oauth/callback').toJson(),
        loadExampleJson('reqOAuthStart'),
      );
      expect(
        const OAuthCallbackRequest(
          code: 'example-code',
          state: 'abcdef0123456789abcdef0123456789',
          codeVerifier: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        ).toJson(),
        loadExampleJson('reqOAuthCallback'),
      );
      expect(
        const OAuthLinkRequest(linkToken: 'link-token-example-0123456789abcdef').toJson(),
        loadExampleJson('reqOAuthLink'),
      );
    });

    test('服务器、频道与审核请求', () {
      expect(
        const CreateServerRequest(
          name: "Alice's Voice Server",
          description: 'Self-hosted LiveKit',
          region: 'ap-east',
        ).toJson(),
        loadExampleJson('reqCreateServer'),
      );
      expect(
        const HostEnrollRequest(livekitUrl: 'wss://voice.example.com', publicHost: 'voice.example.com')
            .toJson(),
        loadExampleJson('reqHostEnroll'),
      );
      expect(
        const UpdateServerRequest(
          name: "Alice's Voice Server",
          discoveryVisible: true,
          limits: UpdateServerLimits(maxConcurrentUsers: 100, maxChannels: 20, maxLivestreams: 5),
        ).toJson(),
        loadExampleJson('reqUpdateServer'),
      );
      expect(
        const ChannelWriteRequest(
          name: 'general',
          topic: 'Voice and chat',
          visibility: ChannelVisibility.public,
          whitelistEnabled: false,
          maxMembers: Present<int?>(50),
        ).toJson(),
        loadExampleJson('reqChannelWrite'),
      );
      expect(const JoinChannelRequest().toJson(), loadExampleJson('reqJoinChannel'));
      expect(
        const SetMemberRoleRequest(role: ServerRole.admin).toJson(),
        loadExampleJson('reqSetMemberRole'),
      );
      expect(
        ModerationRequest(
          userId: '019a0000-0000-7000-8000-000000000002',
          reason: const Present<String?>('spam'),
          expiresAt: Present<DateTime?>(DateTime.utc(2026, 12, 25, 9)),
        ).toJson(),
        loadExampleJson('reqModeration'),
      );
    });

    test('消息、附件与资料请求', () {
      expect(
        const PostMessageRequest(content: 'Hello from Windows!').toJson(),
        loadExampleJson('reqPostMessage'),
      );
      expect(
        const UploadAuthorizationRequest(
          filename: 'notes.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 5000000000,
          sha256Hex: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        ).toJson(),
        loadExampleJson('reqUploadAuthorization'),
      );
      expect(
        const CreateUploadSessionRequest(
          filename: 'notes.pdf',
          mimeType: 'application/pdf',
          totalBytes: 5000000000,
          sha256Hex: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        ).toJson(),
        loadExampleJson('reqCreateUploadSession'),
      );
      expect(
        const CompleteUploadRequest(
          totalBytes: 5000000000,
          sha256Hex: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          filename: 'notes.pdf',
          mimeType: 'application/pdf',
        ).toJson(),
        loadExampleJson('reqCompleteUpload'),
      );
      expect(
        const UpdateProfileRequest(
          displayName: 'Alice',
          bio: 'Voice community owner',
          statusMessage: 'Online',
          expectedVersion: 2,
        ).toJson(),
        loadExampleJson('reqUpdateProfile'),
      );
    });

    test('直播请求', () {
      expect(
        const CreateLivestreamRequestRequest(
          channelId: '019a0000-0000-7000-8000-000000000004',
          title: 'Live Coding',
          coverUrl: 'https://cdn.example.com/covers/live.webp',
        ).toJson(),
        loadExampleJson('reqCreateLivestreamRequest'),
      );
      expect(
        const LivestreamDecisionRequest(
          approved: true,
          title: 'Live Coding',
          coverUrl: Present<String?>('https://cdn.example.com/covers/live.webp'),
        ).toJson(),
        loadExampleJson('reqLivestreamDecision'),
      );
      expect(
        const ReportLivestreamRequest(reason: 'offensive content').toJson(),
        loadExampleJson('reqReportLivestream'),
      );
    });

    test('Present 区分省略、显式 null 与赋值', () {
      const UpdateServerRequest omitted = UpdateServerRequest(name: 'n');
      expect(omitted.toJson().containsKey('region'), isFalse);
      const UpdateServerRequest cleared = UpdateServerRequest(region: Present<String?>(null));
      expect(cleared.toJson(), <String, Object?>{'region': null});
      const UpdateServerRequest region = UpdateServerRequest(region: Present<String?>('ap-east'));
      expect(region.toJson(), <String, Object?>{'region': 'ap-east'});
    });
  });
}
