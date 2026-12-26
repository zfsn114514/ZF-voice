import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/features/live/live_api.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);
  final http.Response Function(http.BaseRequest request) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final http.Response response = handler(request);
    return Future.value(http.StreamedResponse(
      Stream<List<int>>.value(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
    ));
  }
}

http.Response _resp(Object? body, [int status = 200]) => http.Response.bytes(
      Uint8List.fromList(utf8.encode(jsonEncode(body))),
      status,
      headers: <String, String>{'Content-Type': 'application/json'},
    );

void main() {
  group('直播链路（任务 36–38 / FR-10，站点实测契约）', () {
    test('开播登记 → 201 {liveId, room}，主播令牌走 rtc/livekit-token 且 channelId=房间名', () async {
      final List<http.BaseRequest> calls = <http.BaseRequest>[];
      final LiveApi api = LiveApi(
        client: _FakeClient((http.BaseRequest req) {
          calls.add(req);
          final Map<String, Object?> body = jsonDecode((req as http.Request).body) as Map<String, Object?>;
          if (req.url.path == '/api/voice/live') {
            expect(body['title'], '测试直播');
            return _resp(<String, Object?>{'ok': true, 'liveId': 'L1', 'room': 'live-L1'}, 201);
          }
          expect(req.url.path, '/api/voice/rtc/livekit-token');
          expect(body['channelId'], 'live-L1');
          return _resp(<String, Object?>{
            'token': 'publish-token',
            'room': 'live-L1',
          });
        }),
        siteBaseUrl: 'https://site.test',
      );

      final LiveCredentials started = await api.startBroadcast(title: '测试直播');
      expect(started.room, 'live-L1');
      expect(started.token, '');

      final LiveCredentials publish = await api.publishToken(liveRoom: 'live-L1');
      expect(publish.token, 'publish-token');
      expect(calls.length, 2);
    });

    test('观看令牌：subscriber=true，回传 livekitUrl', () async {
      final LiveApi api = LiveApi(
        client: _FakeClient((http.BaseRequest req) {
          expect(req.url.path, '/api/voice/live/L1/token');
          return _resp(<String, Object?>{
            'ok': true,
            'token': 'watch-token',
            'room': 'live-L1',
            'subscriber': true,
            'livekitUrl': 'wss://voice.zfsnnb.dpdns.org',
          });
        }),
        siteBaseUrl: 'https://site.test',
      );

      final LiveCredentials watch = await api.watchToken('L1');
      expect(watch.subscriber, isTrue);
      expect(watch.livekitUrl, 'wss://voice.zfsnnb.dpdns.org');
      expect(watch.token, 'watch-token');
    });

    test('列表匿名可读，viewerSoftCap 原样透传（默认 20）', () async {
      final LiveApi api = LiveApi(
        client: _FakeClient((http.BaseRequest req) {
          expect(req.url.path, '/api/voice/live');
          expect(req.headers.containsKey('Authorization'), isFalse);
          return _resp(<String, Object?>{
            'streams': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'L1',
                'title': '正在直播',
                'ownerName': '主播',
                'viewerCount': 3,
                'viewerSoftCap': 20,
                'room': 'live-L1',
              },
            ],
          });
        }),
        siteBaseUrl: 'https://site.test',
      );

      final List<LiveStreamSummary> streams = await api.list();
      expect(streams.length, 1);
      expect(streams.first.viewerSoftCap, 20);
      expect(streams.first.ownerName, '主播');
    });
  });
}
