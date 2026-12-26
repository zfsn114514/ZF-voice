/// 房间控制器测试：进房凭据、房间名绑定、逐人音量、自动回房状态机（FR-07 / AC-11~14）。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/features/auth/auth_api.dart';
import 'package:zfvoice_client/features/auth/auth_controller.dart';
import 'package:zfvoice_client/features/auth/auth_models.dart';
import 'package:zfvoice_client/features/auth/token_store.dart';
import 'package:zfvoice_client/features/room/rejoin_store.dart';
import 'package:zfvoice_client/features/room/room_api.dart';
import 'package:zfvoice_client/features/room/room_controller.dart';
import 'package:zfvoice_client/features/room/voice_gate.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';

import '../voice/voice_test_support.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);
  final http.Response Function(http.Request request) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final http.Request req = http.Request(request.method, request.url)
      ..headers.addAll(request.headers)
      ..body = (request as http.Request).body;
    final http.Response response = handler(req);
    return Future.value(http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
    ));
  }

  @override
  void close() {}
}

http.Response _resp(Object? body, [int status = 200]) => http.Response.bytes(
      Uint8List.fromList(utf8.encode(jsonEncode(body))),
      status,
      headers: const <String, String>{'Content-Type': 'application/json'},
    );

Map<String, Object?> _joinBody(String channelId) => <String, Object?>{
      'channel': <String, Object?>{'id': channelId, 'serverId': 'srv-1'},
      'selfHosted': <String, Object?>{
        'url': 'wss://lk.example.com:7880',
        'token': 'lk-jwt-123',
      },
      'transport': 'livekit',
      'iceServers': <Object?>[
        <String, Object?>{'urls': <String>['stun:stun.example.com']},
      ],
    };

Future<AuthController> _authedAuth() async {
  final AuthController auth = AuthController(
    api: AuthApi(controlPlaneBaseUrl: 'https://mirror.test', siteBaseUrl: 'https://site.test'),
    tokenStore: MemoryTokenStore(),
  );
  await auth.applySession(const AuthSession(
    token: 'jwt-abc',
    user: AuthUser(
      id: 'u1',
      username: 'u1',
      displayName: '测试用户',
      role: AuthRole.user,
    ),
  ));
  return auth;
}

void main() {
  group('RoomController 进房', () {
    late FakeVoiceGateway gateway;
    late RoomApi roomApi;
    late AuthController auth;

    Future<RoomController> buildController({
      RejoinStore? rejoinStore,
      http.Response Function(http.Request)? handler,
    }) async {
      auth = await _authedAuth();
      roomApi = RoomApi(
        client: _FakeClient(handler ?? (http.Request req) => _resp(_joinBody('ch-1'))),
        siteBaseUrl: 'https://site.test',
      );
      gateway = FakeVoiceGateway();
      final RoomController controller = RoomController(
        auth: auth,
        roomApi: roomApi,
        gateway: gateway,
        settingsStore: MemoryVoiceSettingsStore(),
        rejoinStore: rejoinStore ?? InMemoryRejoinStore(),
      );
      addTearDown(controller.dispose);
      return controller;
    }

    test('进房成功：房间名固定为 channelId，凭据落到网关连接请求', () async {
      final RoomController controller = await buildController(
        rejoinStore: InMemoryRejoinStore(),
      );

      final bool ok = await controller.join(channelId: 'ch-1', password: null);

      expect(ok, isTrue);
      expect(controller.phase, VoiceConnectionPhase.connected);
      expect(gateway.connects, hasLength(1));
      final VoiceGatewayConnectRequest request = gateway.connects.single;
      expect(request.roomName, 'ch-1');
      expect(request.url, 'wss://lk.example.com:7880');
      expect(request.token, 'lk-jwt-123');
      expect(controller.participants, hasLength(2));
    });

    test('私有频道口令随 join 请求发出', () async {
      final List<String> bodies = <String>[];
      final RoomController controller = await buildController(
        handler: (http.Request req) {
          bodies.add(req.body);
          return _resp(_joinBody('ch-2'));
        },
      );

      await controller.join(channelId: 'ch-2', password: 'secret-123');

      expect(bodies.single, contains('"password":"secret-123"'));
      expect(gateway.connects.single.roomName, 'ch-2');
    });

    test('逐人音量：写入网关并持久化偏好', () async {
      final RoomController controller = await buildController(
        rejoinStore: InMemoryRejoinStore(),
      );
      await controller.join(channelId: 'ch-1');

      final bool ok = await controller.setParticipantVolume('remote-1', 1.5);

      expect(ok, isTrue);
      expect(gateway.participantVolumes['remote-1'], closeTo(1.5, 1e-9));
      expect(controller.participantVolume('remote-1'), closeTo(1.5, 1e-9));
    });

    test('无 LiveKit 凭据：进入 failed 并给出可读文案', () async {
      final RoomController controller = await buildController(
        rejoinStore: InMemoryRejoinStore(),
        handler: (http.Request req) => _resp(<String, Object?>{
          'channel': <String, Object?>{'id': 'ch-1'},
          'transport': 'mesh',
          'notice': '尚未配置 Cloudflare Realtime SFU 凭据，当前使用本地直连降级模式',
        }),
      );

      final bool ok = await controller.join(channelId: 'ch-1');

      expect(ok, isFalse);
      expect(controller.phase, VoiceConnectionPhase.failed);
      expect(controller.errorText, contains('Cloudflare'));
      expect(gateway.connects, isEmpty);
    });

    test('进房请求打到 /api/voice/channels/:id/join', () async {
      String? path;
      final RoomController controller = await buildController(
        handler: (http.Request req) {
          path = req.url.path;
          return _resp(_joinBody('ch-9'));
        },
      );

      await controller.join(channelId: 'ch-9');

      expect(path, '/api/voice/channels/ch-9/join');
    });

    test('单人放大监听：只保留目标成员，其余远端静音；再次点按取消', () async {
      final RoomController controller = await buildController();
      await controller.join(channelId: 'ch-1');
      gateway.emitJoined(const VoiceParticipant(
        identity: 'remote-2',
        name: '二号',
        isLocal: false,
        isMuted: false,
        isSpeaking: false,
      ));

      await controller.toggleSoloListen('remote-1');

      expect(controller.isSoloListening, isTrue);
      expect(controller.soloIdentity, 'remote-1');
      expect(gateway.participantVolumes['remote-1'], closeTo(1.0, 1e-9));
      expect(gateway.participantVolumes['remote-2'], closeTo(0.0, 1e-9));

      await controller.toggleSoloListen('remote-1');

      expect(controller.isSoloListening, isFalse);
      expect(gateway.participantVolumes['remote-2'], closeTo(1.0, 1e-9));
    });

    test('说话方式与 PTT 开关双向同步', () async {
      final RoomController controller = await buildController();

      controller.setMode(VoiceActivationMode.pushToTalk);
      expect(controller.pttEnabled, isTrue);
      expect(controller.mode, VoiceActivationMode.pushToTalk);

      await controller.setPttEnabled(false);
      expect(controller.pttEnabled, isFalse);
      expect(controller.mode, VoiceActivationMode.voiceActivation);
    });
  });

  group('自动回房状态机', () {
    test('偏好开启且记录了频道：恢复后自动进房', () async {
      final RejoinStore store = InMemoryRejoinStore(
        const RejoinPreference(enabled: true, lastChannelId: 'ch-1'),
      );
      final AuthController auth = await _authedAuth();
      final RoomApi roomApi = RoomApi(
        client: _FakeClient((http.Request req) => _resp(_joinBody('ch-1'))),
        siteBaseUrl: 'https://site.test',
      );
      final FakeVoiceGateway gateway = FakeVoiceGateway();
      final RoomController controller = RoomController(
        auth: auth,
        roomApi: roomApi,
        gateway: gateway,
        settingsStore: MemoryVoiceSettingsStore(),
        rejoinStore: store,
      );
      addTearDown(controller.dispose);

      final bool rejoined = await controller.restoreIfNeeded();

      expect(rejoined, isTrue);
      expect(controller.activeChannelId, 'ch-1');
      expect(gateway.connects.single.roomName, 'ch-1');
    });

    test('偏好关闭：不自动回房', () async {
      final RejoinStore store = InMemoryRejoinStore(
        const RejoinPreference(enabled: false, lastChannelId: 'ch-1'),
      );
      final AuthController auth = await _authedAuth();
      final RoomApi roomApi = RoomApi(
        client: _FakeClient((http.Request req) => _resp(_joinBody('ch-1'))),
        siteBaseUrl: 'https://site.test',
      );
      final FakeVoiceGateway gateway = FakeVoiceGateway();
      final RoomController controller = RoomController(
        auth: auth,
        roomApi: roomApi,
        gateway: gateway,
        settingsStore: MemoryVoiceSettingsStore(),
        rejoinStore: store,
      );
      addTearDown(controller.dispose);

      final bool rejoined = await controller.restoreIfNeeded();

      expect(rejoined, isFalse);
      expect(gateway.connects, isEmpty);
    });

    test('运行中关闭自动回房：偏好落盘，恢复不再进房', () async {
      final RejoinStore store = InMemoryRejoinStore(
        const RejoinPreference(enabled: true, lastChannelId: 'ch-1'),
      );
      final AuthController auth = await _authedAuth();
      final RoomApi roomApi = RoomApi(
        client: _FakeClient((http.Request req) => _resp(_joinBody('ch-1'))),
        siteBaseUrl: 'https://site.test',
      );
      final FakeVoiceGateway gateway = FakeVoiceGateway();
      final RoomController controller = RoomController(
        auth: auth,
        roomApi: roomApi,
        gateway: gateway,
        settingsStore: MemoryVoiceSettingsStore(),
        rejoinStore: store,
      );
      addTearDown(controller.dispose);

      await controller.setRejoinEnabled(false);
      final RejoinPreference saved = await store.load();
      expect(saved.enabled, isFalse);

      expect(await controller.restoreIfNeeded(), isFalse);
      expect(gateway.connects, isEmpty);
    });

    test('未登录：不自动回房', () async {
      final RejoinStore store = InMemoryRejoinStore(
        const RejoinPreference(enabled: true, lastChannelId: 'ch-1'),
      );
      final AuthController auth = AuthController(
        api: AuthApi(controlPlaneBaseUrl: 'https://mirror.test', siteBaseUrl: 'https://site.test'),
        tokenStore: MemoryTokenStore(),
      );
      final RoomApi roomApi = RoomApi(
        client: _FakeClient((http.Request req) => _resp(_joinBody('ch-1'))),
        siteBaseUrl: 'https://site.test',
      );
      final FakeVoiceGateway gateway = FakeVoiceGateway();
      final RoomController controller = RoomController(
        auth: auth,
        roomApi: roomApi,
        gateway: gateway,
        settingsStore: MemoryVoiceSettingsStore(),
        rejoinStore: store,
      );
      addTearDown(controller.dispose);

      expect(await controller.restoreIfNeeded(), isFalse);
      expect(gateway.connects, isEmpty);
    });
  });
}
