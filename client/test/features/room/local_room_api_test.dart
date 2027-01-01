import 'dart:convert';

import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/auth/auth_models.dart';
import 'package:zfvoice_client/features/room/local_room_api.dart';
import 'package:zfvoice_client/features/room/room_api.dart';

const AuthUser _user = AuthUser(
  id: 'u-1',
  username: 'alice',
  displayName: 'Alice',
  role: AuthRole.user,
);

void main() {
  test('本机服务可用时返回 LiveKit 凭据且不访问站点 join', () async {
    final MockClient client = MockClient((Request request) async {
      if (request.url.path == '/health') {
        return Response(jsonEncode(<String, Object>{'ok': true}), 200);
      }
      if (request.url.path == '/token') {
        final Map<String, Object?> body =
            jsonDecode(request.body) as Map<String, Object?>;
        expect(body['channelId'], 'ch-1');
        expect(body['userId'], 'u-1');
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
      user: _user,
    );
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
    expect(await api.issueToken(channelId: 'ch-1', user: _user), isNull);
  });
}
