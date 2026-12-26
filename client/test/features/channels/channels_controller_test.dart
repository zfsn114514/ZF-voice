/// 频道控制器测试：列表缓存、最近访问排序、搜索、游客建频道被拒（FR-06 / AC-10）。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/channels/channel_models.dart';
import 'package:zfvoice_client/features/channels/channels_api.dart';
import 'package:zfvoice_client/features/channels/channels_controller.dart';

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

List<Map<String, Object?>> _channelItems() => <Map<String, Object?>>[
      <String, Object?>{'id': 'ch-1', 'name': '阿尔法', 'online': 2, 'visibility': 'public'},
      <String, Object?>{'id': 'ch-2', 'name': '贝塔', 'online': 1, 'visibility': 'public'},
      <String, Object?>{'id': 'ch-3', 'name': '伽马', 'online': 0, 'visibility': 'private'},
    ];

void main() {
  group('ChannelsController', () {
    late ChannelsApi api;
    late InMemoryChannelsCache cache;
    late InMemoryRecentChannelsStore recent;
    late ChannelsController controller;

    ChannelsController build({
      http.Response Function(http.Request)? handler,
      VoidCallback? onUnauthorized,
    }) {
      api = ChannelsApi(
        client: _FakeClient(handler ?? (_) => _resp(<String, Object?>{'items': _channelItems()})),
        siteBaseUrl: 'https://site.test',
      );
      cache = InMemoryChannelsCache();
      recent = InMemoryRecentChannelsStore();
      return ChannelsController(
        api: api,
        cache: cache,
        recentStore: recent,
        onUnauthorized: onUnauthorized,
      );
    }

    test('refresh：解析 items 并写入本地缓存', () async {
      controller = build();
      await controller.refresh(token: 'token-1');

      expect(controller.channels.length, 3);
      expect(controller.channels[0].name, '阿尔法');
      final List<ChannelSummary> cached = await cache.load();
      expect(cached.length, 3);
    });

    test('最近访问靠前，其余按名称排序', () async {
      controller = build();
      await controller.refresh();
      await controller.recordVisit('ch-2');
      await controller.recordVisit('ch-1');

      final List<ChannelSummary> visible = controller.visibleChannels;
      expect(visible.map((ChannelSummary c) => c.id), <String>['ch-1', 'ch-2', 'ch-3']);
    });

    test('搜索按名称过滤', () async {
      controller = build();
      await controller.refresh();
      controller.setQuery('贝塔');
      expect(controller.visibleChannels.map((ChannelSummary c) => c.id), <String>['ch-2']);
    });

    test('游客建频道：服务端 403 中文文案原样上抛', () async {
      controller = build(
        handler: (http.Request req) => _resp(
          <String, Object?>{'error': '游客身份不能创建频道，请用邀请码注册后再试'},
          403,
        ),
      );
      await controller.refresh();

      Object? failure;
      try {
        await controller.createChannel(token: 'guest-token', name: '新频道');
      } on Object catch (e) {
        failure = e;
      }
      expect(failure, isA<ApiFailure>());
      final ApiFailure err = failure as ApiFailure;
      expect(err.code, 'forbidden');
      expect(err.safeMessage, '游客身份不能创建频道，请用邀请码注册后再试');
    });

    test('401：触发 onUnauthorized 回调', () async {
      int unauthorized = 0;
      controller = build(
        handler: (http.Request req) => _resp(<String, Object?>{'error': '登录已失效'}, 401),
        onUnauthorized: () => unauthorized += 1,
      );
      await controller.refresh(token: 'stale');

      expect(unauthorized, 1);
      expect(controller.hasError, isTrue);
    });
  });
}
