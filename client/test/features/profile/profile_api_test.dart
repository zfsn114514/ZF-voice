import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/profile/profile_api.dart';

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
  group('ProfileApi（PATCH /api/voice/me 契约）', () {
    test('头像 dataURL 随 Bearer 头发送，回传用户信息被解析', () async {
      http.Request? sent;
      final ProfileApi api = ProfileApi(
        client: _FakeClient((http.BaseRequest req) {
          sent = req as http.Request;
          return _resp(<String, Object?>{
            'user': <String, Object?>{
              'id': 'u1',
              'displayName': 'ZF试跑',
              'avatarUrl': '/api/voice/avatars/u1',
            },
          });
        }),
        siteBaseUrl: 'https://site.test',
        tokenProvider: () => 'trust-jwt',
      );

      final user = await api.updateMe(avatarDataUrl: 'data:image/png;base64,AAAA');

      expect(sent!.method, 'PATCH');
      expect(sent!.url.path, '/api/voice/me');
      expect(sent!.headers['Authorization'], 'Bearer trust-jwt');
      final Map<String, Object?> body =
          jsonDecode(sent!.body) as Map<String, Object?>;
      expect(body['avatar'], 'data:image/png;base64,AAAA');
      expect(user.id, 'u1');
      expect(user.avatarUrl, '/api/voice/avatars/u1');
    });

    test('昵称与头像可同时更新', () async {
      http.Request? sent;
      final ProfileApi api = ProfileApi(
        client: _FakeClient((http.BaseRequest req) {
          sent = req as http.Request;
          return _resp(<String, Object?>{'user': <String, Object?>{'id': 'u1'}});
        }),
        siteBaseUrl: 'https://site.test',
      );

      await api.updateMe(displayName: '新昵称', avatarDataUrl: 'data:image/png;base64,BBBB');

      final Map<String, Object?> body =
          jsonDecode(sent!.body) as Map<String, Object?>;
      expect(body['displayName'], '新昵称');
      expect(body['avatar'], 'data:image/png;base64,BBBB');
    });

    test('无更新内容抛 bad_request', () async {
      final ProfileApi api = ProfileApi(
        client: _FakeClient((_) => _resp(<String, Object?>{}, 400)),
        siteBaseUrl: 'https://site.test',
      );

      expect(
        () => api.updateMe(),
        throwsA(isA<ApiFailure>().having((e) => e.code, 'code', 'bad_request')),
      );
    });

    test('401 映射为未登录错误', () async {
      final ProfileApi api = ProfileApi(
        client: _FakeClient((_) => _resp(<String, Object?>{}, 401)),
        siteBaseUrl: 'https://site.test',
      );

      expect(
        () => api.updateMe(avatarDataUrl: 'data:image/png;base64,CCCC'),
        throwsA(isA<ApiFailure>().having((e) => e.code, 'code', 'unauthorized')),
      );
    });
  });
}
