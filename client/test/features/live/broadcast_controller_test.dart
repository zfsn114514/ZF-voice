/// 开播控制器测试：标题必填校验、201 登记解析、心跳连续 3 次失败自动结束。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/live/broadcast_controller.dart';
import 'package:zfvoice_client/features/live/live_api.dart';
import 'package:zfvoice_client/features/live/live_policy.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);
  final http.Response Function(http.Request request) handler;
  final List<http.Request> calls = <http.Request>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final http.Request req = request is http.Request
        ? request
        : http.Request(request.method, request.url)
          ..headers.addAll(request.headers);
    calls.add(req);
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

LiveApi _api(_FakeClient client) => LiveApi(client: client, siteBaseUrl: 'https://site.test');

void main() {
  group('BroadcastController 开播链路（FR-10 / AC-19）', () {
    test('标题为空/超长/含尖括号被本地拦截，不发请求', () {
      expect(LivePolicy.validateTitle(''), '请填写直播标题');
      expect(LivePolicy.validateTitle('   '), '请填写直播标题');
      expect(LivePolicy.validateTitle('a' * 25), '标题不能超过 24 个字符');
      expect(LivePolicy.validateTitle('<标题>'), contains('不能包含'));
      expect(LivePolicy.validateTitle('正常标题'), isNull);
    });

    test('开播：201 登记 + 取推流令牌成功，状态进入直播', () async {
      final _FakeClient client = _FakeClient((http.Request req) {
        if (req.url.path == '/api/voice/live') {
          return _resp(<String, Object?>{'ok': true, 'liveId': 'L1', 'room': 'live-L1'}, 201);
        }
        expect(req.url.path, '/api/voice/rtc/livekit-token');
        return _resp(<String, Object?>{'token': 'publish-token', 'room': 'live-L1'});
      });
      final BroadcastController controller = BroadcastController(api: _api(client));

      await controller.start(title: '测试直播');

      expect(controller.state, BroadcastState.live);
      expect(controller.liveId, 'L1');
      expect(controller.room, 'live-L1');
      expect(controller.publishCredentials?.token, 'publish-token');
      expect(client.calls.length, 2);
      controller.dispose();
    });

    test('心跳连续失败 3 次（≈90s）自动结束并回滚站点登记', () async {
      bool heartbeatFailed = false;
      final _FakeClient client = _FakeClient((http.Request req) {
        if (req.url.path == '/api/voice/live') {
          return _resp(<String, Object?>{'liveId': 'L1', 'room': 'live-L1'}, 201);
        }
        if (req.url.path == '/api/voice/rtc/livekit-token') {
          return _resp(<String, Object?>{'token': 't', 'room': 'live-L1'});
        }
        if (req.url.path == '/api/voice/live/L1/heartbeat') {
          heartbeatFailed = true;
          return _resp(<String, Object?>{'ok': false, 'error': '服务异常'}, 500);
        }
        if (req.method == 'PATCH' && req.url.path == '/api/voice/live/L1') {
          return _resp(<String, Object?>{'liveId': 'L1'});
        }
        return _resp(<String, Object?>{}, 404);
      });
      final BroadcastController controller = BroadcastController(api: _api(client));
      await controller.start(title: '测试直播');

      await controller.heartbeatOnce();
      expect(controller.heartbeatFailures, 1);
      expect(controller.state, BroadcastState.live);

      await controller.heartbeatOnce();
      expect(controller.heartbeatFailures, 2);
      expect(controller.state, BroadcastState.live);

      await controller.heartbeatOnce();
      expect(heartbeatFailed, isTrue);
      expect(controller.heartbeatFailures, LivePolicy.maxHeartbeatFailures);
      expect(controller.state, BroadcastState.ended);
      expect(controller.autoEnded, isTrue);
      expect(controller.notice, contains('自动结束'));

      final bool patched = client.calls
          .any((http.Request r) => r.method == 'PATCH' && r.url.path == '/api/voice/live/L1');
      expect(patched, isTrue);
      controller.dispose();
    });

    test('心跳成功清零失败计数', () async {
      int heartbeatCalls = 0;
      final _FakeClient client = _FakeClient((http.Request req) {
        if (req.url.path == '/api/voice/live') {
          return _resp(<String, Object?>{'liveId': 'L1', 'room': 'live-L1'}, 201);
        }
        if (req.url.path == '/api/voice/rtc/livekit-token') {
          return _resp(<String, Object?>{'token': 't', 'room': 'live-L1'});
        }
        heartbeatCalls += 1;
        return _resp(<String, Object?>{'liveId': 'L1', 'heartbeat': 1});
      });
      final BroadcastController controller = BroadcastController(api: _api(client));
      await controller.start(title: '测试直播');

      await controller.heartbeatOnce();
      expect(controller.heartbeatFailures, 0);
      expect(controller.state, BroadcastState.live);
      expect(heartbeatCalls, 1);
      controller.dispose();
    });

    test('手动结束直播调用 PATCH 并复位', () async {
      final _FakeClient client = _FakeClient((http.Request req) {
        if (req.url.path == '/api/voice/live') {
          return _resp(<String, Object?>{'liveId': 'L1', 'room': 'live-L1'}, 201);
        }
        if (req.url.path == '/api/voice/rtc/livekit-token') {
          return _resp(<String, Object?>{'token': 't', 'room': 'live-L1'});
        }
        return _resp(<String, Object?>{'liveId': 'L1'});
      });
      final BroadcastController controller = BroadcastController(api: _api(client));
      await controller.start(title: '测试直播');
      await controller.end();

      expect(controller.state, BroadcastState.idle);
      expect(controller.liveId, isNull);
      final bool patched = client.calls
          .any((http.Request r) => r.method == 'PATCH' && r.url.path == '/api/voice/live/L1');
      expect(patched, isTrue);
      controller.dispose();
    });
  });

  group('LiveApi 错误映射（AC-19 观众软上限 20）', () {
    test('429 观众超限原样呈现服务端文案，不重试', () async {
      final _FakeClient client = _FakeClient((http.Request req) => _resp(
            <String, Object?>{'ok': false, 'error': '本场直播观众已达上限（20 人），请稍后再试'},
            429,
          ));
      final LiveApi api = LiveApi(client: client, siteBaseUrl: 'https://site.test');

      late final ApiFailure failure;
      try {
        await api.watchToken('L1');
        fail('应抛 429');
      } on ApiFailure catch (err) {
        failure = err;
      }
      expect(failure.statusCode, 429);
      expect(failure.code, 'rate_limited');
      expect(failure.safeMessage, contains('本场直播观众已达上限（20 人）'));
    });

    test('观看令牌解析 subscriber=true / viewerCount / livekitUrl', () async {
      final _FakeClient client = _FakeClient((http.Request req) => _resp(<String, Object?>{
            'ok': true,
            'token': 'watch-token',
            'room': 'live-L1',
            'subscriber': true,
            'livekitUrl': 'wss://voice.zfsnnb.dpdns.org',
            'viewerCount': 3,
          }));
      final LiveApi api = LiveApi(client: client, siteBaseUrl: 'https://site.test');
      final LiveCredentials creds = await api.watchToken('L1');
      expect(creds.subscriber, isTrue);
      expect(creds.viewerCount, 3);
      expect(creds.livekitUrl, 'wss://voice.zfsnnb.dpdns.org');
    });
  });
}
