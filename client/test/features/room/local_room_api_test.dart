import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:zfvoice_client/features/room/local_room_api.dart';
import 'package:zfvoice_client/features/room/room_api.dart';

void main() {
  test('本机服务可用时仅凭 localSession 换取 LiveKit 凭据', () async {
    int tokenCalls = 0;
    final MockClient client = MockClient((Request request) async {
      if (request.url.path == '/health') {
        return Response(
          jsonEncode(<String, Object>{'ok': true, 'livekit': 'ws://127.0.0.1:7880', 'version': 1}),
          200,
        );
      }
      if (request.url.path == '/token') {
        tokenCalls++;
        final Map<String, Object?> body =
            jsonDecode(request.body) as Map<String, Object?>;
        expect(body['channelId'], 'ch-1');
        expect(body['localSession'], 'signed-local-session');
        // 严禁向本机发送明文身份字段
        expect(body.containsKey('userId'), isFalse);
        expect(body.containsKey('displayName'), isFalse);
        expect(body.containsKey('role'), isFalse);
        return Response(
          jsonEncode(<String, Object>{
            'ok': true,
            'url': 'ws://127.0.0.1:7880',
            'token': 'local-token',
          }),
          200,
        );
      }
      return Response('{}', 404);
    });
    final LocalRoomApi api = LocalRoomApi(client: client);
    final JoinResult? result = await api.issueToken(
      channelId: 'ch-1',
      localSession: 'signed-local-session',
    );
    expect(tokenCalls, 1);
    expect(result, isNotNull);
    expect(result!.url, 'ws://127.0.0.1:7880');
    expect(result.token, 'local-token');
    expect(result.channelId, 'ch-1');
  });

  test('本机服务不可用时返回 null 以便回退站点', () async {
    final MockClient client = MockClient((Request request) async {
      return Response('', 500);
    });
    final LocalRoomApi api = LocalRoomApi(client: client);
    expect(
      await api.issueToken(channelId: 'ch-1', localSession: 'signed-local-session'),
      isNull,
    );
  });

  test('旧版服务（/health 泄露 apiKey）视为需升级，不请求 /token', () async {
    int tokenCalls = 0;
    final MockClient client = MockClient((Request request) async {
      if (request.url.path == '/health') {
        return Response(
          jsonEncode(<String, Object>{'ok': true, 'apiKey': 'dev-key'}),
          200,
        );
      }
      tokenCalls++;
      return Response('{}', 200);
    });
    final LocalRoomApi api = LocalRoomApi(client: client);
    expect(await api.isAvailable(), isFalse);
    expect(
      await api.issueToken(channelId: 'ch-1', localSession: 'signed-local-session'),
      isNull,
    );
    expect(tokenCalls, 0);
  });

  test('本机服务拒绝凭证（403）时返回 null 以便回退站点', () async {
    final MockClient client = MockClient((Request request) async {
      if (request.url.path == '/health') {
        return Response(
          jsonEncode(<String, Object>{'ok': true, 'version': 1}),
          200,
        );
      }
      return Response(jsonEncode(<String, Object>{'ok': false}), 403);
    });
    final LocalRoomApi api = LocalRoomApi(client: client);
    expect(
      await api.issueToken(channelId: 'ch-1', localSession: 'bad-session'),
      isNull,
    );
  });

  test('缺少 localSession 时不发起任何请求', () async {
    int calls = 0;
    final MockClient client = MockClient((Request request) async {
      calls++;
      return Response('{}', 200);
    });
    final LocalRoomApi api = LocalRoomApi(client: client);
    expect(await api.issueToken(channelId: 'ch-1', localSession: ''), isNull);
    expect(calls, 0);
  });
}
