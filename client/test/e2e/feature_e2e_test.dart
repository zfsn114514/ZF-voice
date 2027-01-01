/// ZFVoice 全功能真连 E2E（手动/本地环境运行，不进 CI 默认集）。
///
/// 依赖本地全栈：
/// - 镜像控制面：http://127.0.0.1:8789（wrangler dev --test-scheduled，供 /__scheduled 触发 reconcile）
/// - 站点 Worker：http://127.0.0.1:8788（wrangler.local.toml，本地 D1/KV/DO）
/// - 两侧共享 VOICE_TRUST_SECRET / VOICE_SYNC_SECRET；站点 .dev.vars 配真实 LiveKit 密钥对
/// - 媒体服务器：真实站点 LiveKit（wss://voice.zfsnnb.dpdns.org，UDP mux 50000）
///
/// 用客户端自己的 API 类走真实 HTTP/WS，逐功能输出 PASS/FAIL；
/// 后端不可达时整组自动跳过（CI 无本地栈也能跑常规测试集）。
///
/// 运行：flutter test test/e2e/feature_e2e_test.dart
///   可用环境变量：E2E_CONTROL_PLANE / E2E_SITE 覆盖基址。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/features/auth/auth_api.dart';
import 'package:zfvoice_client/features/bootstrap/bootstrap_api.dart';
import 'package:zfvoice_client/features/channels/channel_models.dart';
import 'package:zfvoice_client/features/channels/channels_api.dart';
import 'package:zfvoice_client/features/chat/attachment_policy.dart';
import 'package:zfvoice_client/features/chat/chat_socket.dart';
import 'package:zfvoice_client/features/chat/site_files_api.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/live/live_api.dart';
import 'package:zfvoice_client/features/profile/profile_api.dart';
import 'package:zfvoice_client/features/room/room_api.dart';
import 'package:zfvoice_client/features/update/update_checker.dart';

final String _mirror =
    Platform.environment['E2E_CONTROL_PLANE'] ?? 'http://127.0.0.1:8789';
final String _site = Platform.environment['E2E_SITE'] ?? 'http://127.0.0.1:8788';

Future<void> main() async {
  // 可达性探测：任一后端不通则整组跳过。
  bool stackUp = false;
  try {
    final http.Response ping = await http
        .get(Uri.parse('$_site/api/voice/config'))
        .timeout(const Duration(seconds: 5));
    stackUp = ping.statusCode == 200;
  } on Object {
    stackUp = false;
  }

  final String runId = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
  final String username = 'e2e_$runId';
  const String password = 'e2e-pass-0123456789';

  String? token;
  String? channelId;
  String? joinServerId;

  final AuthApi authApi = AuthApi(
    controlPlaneBaseUrl: _mirror,
    siteBaseUrl: _site,
  );
  final ChannelsApi channelsApi = ChannelsApi(siteBaseUrl: _site);
  final RoomApi roomApi = RoomApi(siteBaseUrl: _site);
  final LiveApi liveApi = LiveApi(
    siteBaseUrl: _site,
    tokenProvider: () => token,
  );
  final ProfileApi profileApi = ProfileApi(
    siteBaseUrl: _site,
    tokenProvider: () => token,
  );
  final BootstrapApi bootstrapApi = BootstrapApi(siteBaseUrl: _site);
  final Directory e2eDownloadDir =
      await Directory.systemTemp.createTemp('zfe2e-download');
  final SiteFilesApi filesApi = SiteFilesApi(
    siteBaseUrl: _site,
    // 测试 VM 没有 path_provider 平台通道：注入下载目录，避免 ServicesBinding 未初始化。
    directoryProvider: () async => e2eDownloadDir,
  );

  test('环境自检：镜像/站点配置可读', () async {
    expect(stackUp, isTrue, reason: '本地全栈未运行（$_mirror / $_site）');
    final http.Response config =
        await http.get(Uri.parse('$_site/api/voice/config'));
    expect(config.statusCode, 200);
    // ignore: avoid_print
    print('[PASS] 环境自检：站点 /api/voice/config 200');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');

  test('注册：镜像 /v1/auth/register 签发互信令牌', () async {
    final session = await authApi.register(
      username: username,
      displayName: 'E2E 测试账号',
      password: password,
    );
    token = session.token;
    expect(token, isNotEmpty);
    expect(session.user.username, username);
    // ignore: avoid_print
    print('[PASS] 注册 + 互信令牌（${token!.length} 字符）');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');

  test('登录：正确密码成功', () async {
    final session = await authApi.login(username, password);
    expect(session.token, isNotEmpty);
    // ignore: avoid_print
    print('[PASS] 登录');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');

  test('登录：错误密码被拒（4xx 合同错误）', () async {
    await expectLater(
      authApi.login(username, 'wrong-pass-9876543210'),
      throwsA(isA<Object>().having(
        (e) => e.runtimeType.toString(),
        'failure-type',
        isNot('AuthSession'),
      )),
    );
    // ignore: avoid_print
    print('[PASS] 错误密码拒绝');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');

  test('游客登录：role=guest', () async {
    final session = await authApi.guest();
    expect(session.token, isNotEmpty);
    expect(session.user.isGuest, isTrue);
    // ignore: avoid_print
    print('[PASS] 游客登录');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');

  test('跨服务信任：reconcile 推送后站点 /api/voice/me 认镜像令牌', () async {
    expect(token, isNotNull);
    // 触发镜像定时任务（reconcile 推送账号到站点）。
    final http.Response sched = await http.get(Uri.parse(
        '$_mirror/__scheduled?cron=*%2F10+*+*+*+*'));
    expect(sched.statusCode, 200);
    // 站点侧校验互信 JWT + voice_users 匹配。
    final http.Response me = await http.get(
      Uri.parse('$_site/api/voice/me'),
      headers: <String, String>{'Authorization': 'Bearer $token'},
    );
    expect(me.statusCode, 200, reason: me.body);
    final Object? decoded = jsonDecode(me.body);
    expect((decoded as Map<String, Object?>)['ok'], isTrue);
    // ignore: avoid_print
    print('[PASS] 站点认可镜像签发的 Bearer 令牌');
  }, timeout: const Timeout(Duration(seconds: 60)), skip: stackUp ? false : '本地全栈未运行');

  test('资料更新：PATCH /api/voice/me 改显示名', () async {
    final user = await profileApi.updateMe(
      displayName: 'E2E 改名 $runId',
    );
    expect(user.displayName, contains('E2E'));
    // ignore: avoid_print
    print('[PASS] 资料更新');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');

  test('引导：GET /api/voice/bootstrap 匿名可读', () async {
    final result = await bootstrapApi.fetch();
    expect(result.channels, isNotNull);
    // ignore: avoid_print
    print('[PASS] 引导数据（频道 ${result.channels.length} 个）');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');

  test('频道：匿名列表 + 用户创建私有频道 + 改名 + 口令进房/拒错口令', () async {
    final anonList = await channelsApi.fetchChannels();
    expect(anonList, isA<List<ChannelSummary>>());

    final created = await channelsApi.createChannel(
      token: token,
      name: 'e2e-room-$runId',
      descr: 'E2E 自动化测试频道',
      visibility: 'private',
      password: 'e2e-secret',
      backend: 'self_hosted',
      host: 'voice.zfsnnb.dpdns.org',
      port: 443,
      tls: true,
    );
    channelId = created.id;
    expect(channelId, isNotNull);

    final updated = await channelsApi.updateChannel(
      token: token,
      id: channelId!,
      name: 'e2e-room-$runId-v2',
    );
    expect(updated.name, 'e2e-room-$runId-v2');

    // 错口令被拒。
    await expectLater(
      roomApi.join(token: token!, channelId: channelId!, password: 'wrong'),
      throwsA(isA<Object>()),
    );
    // 正确口令进房：拿到 LiveKit 地址 + 令牌 + 聊天 wsUrl。
    final join = await roomApi.join(
      token: token!,
      channelId: channelId!,
      password: 'e2e-secret',
    );
    expect(join.hasLivekit, isTrue,
        reason: 'join 应返回 selfHosted url+token');
    expect(join.url, contains('voice.zfsnnb.dpdns.org'));
    expect(join.hasChatSocket, isTrue, reason: 'join 应返回聊天 wsUrl');
    joinServerId = join.serverId;
    // ignore: avoid_print
    print('[PASS] 频道 CRUD + 私有口令进房（LiveKit=${join.url}）');
  }, timeout: const Timeout(Duration(seconds: 60)), skip: stackUp ? false : '本地全栈未运行');

  test('聊天：房间 WebSocket 握手 hello / ping-pong / 发言广播', () async {
    expect(channelId, isNotNull);
    final join = await roomApi.join(
      token: token!,
      channelId: channelId!,
      password: 'e2e-secret',
    );
    final transport =
        await IOChatTransport.connect(join.wsUrl!, bearerToken: token);
    final Future<Map<String, Object?>?> next = () async {
      await for (final Map<String, Object?> event in transport.events) {
        return event;
      }
      return null;
    }();

    final Map<String, Object?>? hello = await next.timeout(
      const Duration(seconds: 15),
      onTimeout: () => null,
    );
    expect(hello?['t'], 'hello', reason: '首事件应为 hello');

    transport.send(<String, Object?>{
      't': 'ping',
      'ts': DateTime.now().millisecondsSinceEpoch,
    });
    bool pongSeen = false;
    bool chatSeen = false;
    final Future<void> traffic = () async {
      await for (final Map<String, Object?> event in transport.events) {
        final String t = event['t']?.toString() ?? '';
        if (t == 'pong') pongSeen = true;
        if (t == 'chat' &&
            event['text']?.toString().contains('e2e-chat-$runId') == true) {
          chatSeen = true;
        }
        if (pongSeen && chatSeen) break;
      }
    }();
    transport.send(<String, Object?>{'t': 'chat', 'text': 'e2e-chat-$runId 你好'});
    await traffic.timeout(
      const Duration(seconds: 20),
      onTimeout: () {},
    );
    transport.close();
    expect(pongSeen, isTrue, reason: '应收到 pong');
    expect(chatSeen, isTrue, reason: '应收到自己的发言广播');
    // ignore: avoid_print
    print('[PASS] 聊天 WebSocket 全链路');
  }, timeout: const Timeout(Duration(seconds: 60)), skip: stackUp ? false : '本地全栈未运行');

  test('附件：8 MiB 策略拦截 + 小文件上传下载一致', () async {
    // 客户端策略：超过 8 MiB 直接拒绝（不经网络）。
    final int maxBytes = 8 * 1024 * 1024;
    final Directory tmp = await Directory.systemTemp.createTemp('zfe2e');
    final File big = File('${tmp.path}${Platform.pathSeparator}big.bin');
    await big.writeAsBytes(List<int>.filled(maxBytes + 1, 0x61));
    final String? reject = AttachmentPolicy.rejectionReason(big.lengthSync());
    expect(reject, isNotNull, reason: '8MiB+ 应被客户端策略拦截');

    final File small = File('${tmp.path}${Platform.pathSeparator}note.txt');
    final List<int> payload = utf8.encode('e2e attachment $runId');
    await small.writeAsBytes(payload);
    final attachment = await filesApi.upload(
      token: token!,
      channelId: channelId!,
      file: small,
    );
    expect(attachment.id, isNotEmpty);
    final File downloaded = await filesApi.download(
      token: token!,
      attachment: attachment,
    );
    expect(await downloaded.readAsBytes(), payload);
    await tmp.delete(recursive: true);
    // ignore: avoid_print
    print('[PASS] 附件上传/下载 + 超限拦截');
  }, timeout: const Timeout(Duration(seconds: 60)), skip: stackUp ? false : '本地全栈未运行');

  test('直播：开播登记 → 主播令牌 → 心跳 → 观众令牌 → 收播', () async {
    final creds = await liveApi.startBroadcast(
      title: 'E2E 直播 $runId',
      channelId: channelId,
    );
    // 站点返回 {liveId, room:"live-<id>"}；客户端凭据 room 即直播房间名。
    final String resolvedLiveId = creds.room.startsWith('live-')
        ? creds.room.substring('live-'.length)
        : creds.room;

    final publisher = await liveApi.publishToken(
      liveRoom: creds.room,
      serverId: joinServerId,
    );
    expect(publisher.token, isNotEmpty);
    expect(publisher.livekitUrl, isNotNull);

    await liveApi.heartbeat(resolvedLiveId);

    final viewer = await liveApi.watchToken(resolvedLiveId);
    expect(viewer.token, isNotEmpty);
    expect(viewer.subscriber, isTrue);

    final catalog = await liveApi.list();
    expect(catalog.any((s) => s.id == resolvedLiveId), isTrue,
        reason: '直播应出现在目录中');

    await liveApi.endBroadcast(resolvedLiveId);
    final after = await liveApi.list();
    expect(after.any((s) => s.id == resolvedLiveId), isFalse,
        reason: '收播后应从目录消失');
    // ignore: avoid_print
    print('[PASS] 直播全流程（登记/令牌/心跳/观众/收播/目录）');
  }, timeout: const Timeout(Duration(seconds: 60)), skip: stackUp ? false : '本地全栈未运行');

  test('语音令牌补发：/api/voice/rtc/livekit-token 签出房间匹配的 JWT', () async {
    final result = await roomApi.issueLivekitToken(
      token: token!,
      serverId: joinServerId ?? '',
      channelId: channelId!,
    );
    expect(result.hasLivekit, isTrue);
    // 解 JWT payload 校验 roomIdentifier / roomClaim 与频道一致。
    final String jwt = result.token!;
    final List<String> parts = jwt.split('.');
    expect(parts.length, 3, reason: '应为标准 JWT');
    final String payload =
        utf8.decode(base64Url.decode(base64Url.normalize(parts[1])));
    final Map<String, Object?> claims =
        (jsonDecode(payload) as Map<String, Object?>);
    final Object? video = claims['video'];
    final String serialized = jsonEncode(video);
    expect(serialized.contains(channelId!), isTrue,
        reason: 'LiveKit grant 应指向频道房间：$serialized');
    // ignore: avoid_print
    print('[PASS] LiveKit 令牌补发（房间=$channelId）');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');

  test('更新检查：GitHub 无 release 时优雅降级', () async {
    final UpdateChecker checker =
        UpdateChecker(transport: IoApiTransport());
    final result = await checker.check();
    // 无 release → null（优雅降级）；有 release → 结果对象。两者都算通过。
    expect(result == null || result.latestVersion.isNotEmpty, isTrue);
    checker.dispose();
    // ignore: avoid_print
    print('[PASS] 更新检查（${result == null ? '无 release，优雅降级' : '有结果'}）');
  }, timeout: const Timeout(Duration(seconds: 60)), skip: stackUp ? false : '本地全栈未运行');

  test('清理：删除测试频道', () async {
    if (channelId != null && token != null) {
      await channelsApi.deleteChannel(token: token, id: channelId!);
    }
    // ignore: avoid_print
    print('[PASS] 清理测试频道 $channelId');
  }, timeout: const Timeout(Duration(seconds: 30)), skip: stackUp ? false : '本地全栈未运行');
}
