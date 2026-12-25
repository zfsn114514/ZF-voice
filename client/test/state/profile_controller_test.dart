import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/profile_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

import 'controller_test_support.dart';

void main() {
  group('ProfileController', () {
    test('加载资料并携带 If-Match 版本更新', () async {
      String? ifMatch;
      final ProfileController controller = ProfileController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            if (request.method == 'PATCH') {
              ifMatch = request.headers[ContractHeaders.ifMatch];
            }
            return jsonResponse(loadExampleJson('profile'));
          },
        ),
      );

      await controller.load();
      expect(controller.status, ViewStatus.ready);
      expect(controller.profile?.version, 3);

      final bool ok = await controller.update(displayName: 'Alice 2');

      expect(ok, isTrue);
      expect(ifMatch, '3');
      expect(controller.conflict, isFalse);
    });

    test('更新头像 URL，空字符串表示清除', () async {
      final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];
      final ProfileController controller = ProfileController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            if (request.method == 'PATCH') {
              bodies.add(decodeJsonBody(request));
            }
            return jsonResponse(loadExampleJson('profile'));
          },
        ),
      );

      await controller.load();
      expect(
        await controller.update(avatarUrl: ' https://cdn.example.com/a.webp '),
        isTrue,
      );
      expect(bodies.last['avatarUrl'], 'https://cdn.example.com/a.webp');
      expect(bodies.last.containsKey('avatarUrl'), isTrue);

      expect(await controller.update(avatarUrl: '  '), isTrue);
      expect(bodies.last.containsKey('avatarUrl'), isTrue);
      expect(bodies.last['avatarUrl'], isNull);
    });

    test('412 冲突时提示并刷新为最新版本', () async {
      int getCount = 0;
      final ProfileController controller = ProfileController(
        await loggedInController(
          onSend: (ApiHttpRequest request) {
            if (request.method == 'PATCH') {
              return errorResponse(
                'precondition_failed',
                'profile version mismatch',
                statusCode: 412,
              );
            }
            getCount += 1;
            final Map<String, Object?> profile =
                Map<String, Object?>.from(loadExampleJson('profile'));
            profile['version'] = 3 + getCount;
            return jsonResponse(profile);
          },
        ),
      );

      await controller.load();
      final bool ok = await controller.update(displayName: 'Alice 2');

      expect(ok, isFalse);
      expect(controller.conflict, isTrue);
      expect(getCount, 2, reason: '冲突后应重新拉取资料');
      expect(controller.profile?.version, 5);
    });
  });
}
