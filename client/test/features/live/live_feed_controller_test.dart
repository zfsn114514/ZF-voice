/// 直播广场控制器测试：列表解析、直播中优先排序、搜索过滤。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/features/live/live_api.dart';
import 'package:zfvoice_client/features/live/live_feed_controller.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);
  final http.Response Function(http.Request request) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final http.Request req = request is http.Request
        ? request
        : http.Request(request.method, request.url)..headers.addAll(request.headers);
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

http.Response _resp(Object? body) => http.Response.bytes(
      Uint8List.fromList(utf8.encode(jsonEncode(body))),
      200,
      headers: const <String, String>{'Content-Type': 'application/json'},
    );

void main() {
  group('LiveFeedController 广场（FR-10 / AC-19）', () {
    test('列表解析：标题 / 主播 / 人数 / 软上限', () async {
      final _FakeClient client = _FakeClient((http.Request req) => _resp(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'liveId': 'L1',
                'title': '正在直播',
                'ownerName': '主播甲',
                'viewerCount': 3,
                'viewerSoftCap': 20,
                'startedAt': 1000,
              },
            ],
          }));
      final LiveApi api = LiveApi(client: client, siteBaseUrl: 'https://site.test');
      final List<LiveStreamSummary> items = await api.list();
      expect(items.length, 1);
      expect(items.first.title, '正在直播');
      expect(items.first.ownerName, '主播甲');
      expect(items.first.viewerCount, 3);
      expect(items.first.viewerSoftCap, 20);
    });

    test('排序：直播中优先，其余按开始时间新到旧', () async {
      final _FakeClient client = _FakeClient((http.Request req) => _resp(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{
                'liveId': 'L-ended',
                'title': '已结束',
                'ownerName': '主播乙',
                'status': 'ended',
                'startedAt': 5000,
              },
              <String, Object?>{
                'liveId': 'L-live-old',
                'title': '较早开播',
                'ownerName': '主播丙',
                'status': 'live',
                'startedAt': 1000,
              },
              <String, Object?>{
                'liveId': 'L-live-new',
                'title': '刚开播',
                'ownerName': '主播丁',
                'status': 'live',
                'startedAt': 4000,
              },
            ],
          }));
      final LiveApi api = LiveApi(client: client, siteBaseUrl: 'https://site.test');
      final LiveFeedController feed = LiveFeedController(api: api);
      await feed.refresh();

      final List<LiveStreamSummary> visible = feed.visibleItems;
      expect(visible.map((LiveStreamSummary e) => e.id).toList(),
          <String>['L-live-new', 'L-live-old', 'L-ended']);
      feed.dispose();
    });

    test('搜索按标题 / 主播名过滤', () async {
      final _FakeClient client = _FakeClient((http.Request req) => _resp(<String, Object?>{
            'items': <Map<String, Object?>>[
              <String, Object?>{'liveId': 'L1', 'title': '音乐直播', 'ownerName': '阿甲'},
              <String, Object?>{'liveId': 'L2', 'title': '游戏直播', 'ownerName': '阿乙'},
            ],
          }));
      final LiveApi api = LiveApi(client: client, siteBaseUrl: 'https://site.test');
      final LiveFeedController feed = LiveFeedController(api: api);
      await feed.refresh();

      expect(feed.visibleItems.length, 2);
      feed.setQuery('音乐');
      expect(feed.visibleItems.map((LiveStreamSummary e) => e.id).toList(), <String>['L1']);
      feed.setQuery('阿乙');
      expect(feed.visibleItems.map((LiveStreamSummary e) => e.id).toList(), <String>['L2']);
      feed.dispose();
    });
  });
}
