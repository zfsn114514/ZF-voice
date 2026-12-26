/// 直播目录控制器：发现分页与本地搜索过滤。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/livestreams_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

import 'controller_test_support.dart';

void main() {
  test('加载直播列表并按标题或服务器过滤', () async {
    final Map<String, Object?> first = loadExampleJson('livestream');
    final Map<String, Object?> second = Map<String, Object?>.from(first)
      ..['livestreamId'] = '019a0000-0000-7000-8000-0000000000bb'
      ..['title'] = '深夜电台'
      ..['serverName'] = '柏林语音站';
    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) => jsonResponse(<String, Object?>{
        'items': <Object?>[first, second],
        'nextCursor': null,
        'hasMore': false,
      }),
    );
    addTearDown(session.dispose);

    final LivestreamsController controller = LivestreamsController(session);
    addTearDown(controller.dispose);

    await controller.load();
    expect(controller.status, ViewStatus.ready);
    expect(controller.visibleItems, hasLength(2));

    controller.setQuery('深夜');
    expect(controller.visibleItems.single.title, '深夜电台');

    controller.setQuery('alice');
    expect(controller.visibleItems.single.title, 'Live Coding');

    controller.setQuery('  ');
    expect(controller.visibleItems, hasLength(2));
  });
}