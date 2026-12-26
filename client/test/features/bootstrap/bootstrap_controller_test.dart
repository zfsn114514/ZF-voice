import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/features/bootstrap/bootstrap_api.dart';
import 'package:zfvoice_client/features/bootstrap/bootstrap_controller.dart';
import 'package:zfvoice_client/features/channels/channel_models.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);
  final http.Response Function(http.Request request) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final http.Request req = http.Request(request.method, request.url)
      ..headers.addAll(request.headers);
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

Map<String, Object?> _bootstrapBody() => <String, Object?>{
      'user': <String, Object?>{'id': 'u1', 'username': 'alice', 'displayName': 'Alice', 'role': 'user'},
      'channels': <Object?>[
        <String, Object?>{'id': 'c1', 'name': '综合频道', 'online': 3, 'visibility': 'public'},
        <String, Object?>{'id': 'c2', 'name': '私密频道', 'online': 1, 'visibility': 'private'},
      ],
      'settings': <String, Object?>{'allowUserPrivateChannels': true},
      'capabilities': <String, Object?>{'livekit': true},
    };

void main() {
  group('bootstrap 拉取（M2 / AC-02 / AC-10）', () {
    test('成功：频道写入缓存，记录上次同步时间，待重试清零', () async {
      final List<String?> authHeaders = <String?>[];
      final BootstrapApi api = BootstrapApi(
        client: _FakeClient((http.Request req) {
          authHeaders.add(req.headers['Authorization']);
          return _resp(_bootstrapBody());
        }),
        siteBaseUrl: 'https://site.test',
      );
      final BootstrapController controller = BootstrapController(api: api);
      addTearDown(controller.dispose);

      await controller.sync(token: 'bearer-abc');

      expect(controller.channels.length, 2);
      expect(controller.channels.first.name, '综合频道');
      expect(controller.lastSyncedAt, isNotNull);
      expect(controller.pendingRetries, 0);
      expect(controller.status, BootstrapStatus.ok);
      expect(authHeaders.any((String? h) => h == 'Bearer bearer-abc'), isTrue);
      expect(controller.settings['allowUserPrivateChannels'], isTrue);
      expect(controller.capabilities['livekit'], isTrue);
    });

    test('匿名拉取：不带 Authorization 头', () async {
      final List<String?> authHeaders = <String?>[];
      final BootstrapApi api = BootstrapApi(
        client: _FakeClient((http.Request req) {
          authHeaders.add(req.headers['Authorization']);
          return _resp(_bootstrapBody());
        }),
        siteBaseUrl: 'https://site.test',
      );
      final BootstrapController controller = BootstrapController(api: api);
      addTearDown(controller.dispose);

      await controller.sync();

      expect(controller.channels.length, 2);
      expect(authHeaders.every((String? h) => h == null), isTrue);
    });

    test('失败：保留缓存频道，待重试 +1，退避自动重试；手动重试可恢复', () async {
      int calls = 0;
      final BootstrapApi api = BootstrapApi(
        client: _FakeClient((http.Request req) {
          calls += 1;
          if (calls == 1) return _resp(<String, Object?>{'code': 'server_error'}, 500);
          return _resp(_bootstrapBody());
        }),
        siteBaseUrl: 'https://site.test',
      );
      final InMemoryChannelsCache cache = InMemoryChannelsCache();
      await cache.saveAll(const <ChannelSummary>[
        ChannelSummary(id: 'old', name: '缓存频道', onlineCount: 0),
      ]);
      final BootstrapController controller = BootstrapController(api: api, cache: cache);
      addTearDown(controller.dispose);
      await controller.loadCache();

      await controller.sync();

      expect(controller.status, BootstrapStatus.failed);
      expect(controller.pendingRetries, 1);
      expect(controller.channels.length, 1);
      expect(controller.channels.first.name, '缓存频道');

      await controller.retryNow();

      expect(controller.status, BootstrapStatus.ok);
      expect(controller.pendingRetries, 0);
      expect(controller.channels.length, 2);
    });

    test('401：触发 onUnauthorized，不自动重试', () async {
      int unauthorized = 0;
      final BootstrapApi api = BootstrapApi(
        client: _FakeClient((http.Request req) =>
            _resp(<String, Object?>{'code': 'unauthorized'}, 401)),
        siteBaseUrl: 'https://site.test',
      );
      final BootstrapController controller = BootstrapController(
        api: api,
        onUnauthorized: () => unauthorized += 1,
      );
      addTearDown(controller.dispose);

      await controller.sync(token: 'stale');

      expect(unauthorized, 1);
      expect(controller.status, BootstrapStatus.failed);
      expect(controller.pendingRetries, 0);
    });
  });
}
