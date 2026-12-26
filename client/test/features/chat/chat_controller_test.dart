import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/config.dart';
import 'package:zfvoice_client/features/chat/chat_controller.dart';
import 'package:zfvoice_client/features/chat/chat_models.dart';
import 'package:zfvoice_client/features/chat/chat_socket.dart';
import 'package:zfvoice_client/features/chat/message_cache.dart';

class _FakeTransport implements ChatTransport {
  _FakeTransport();

  final StreamController<Map<String, Object?>> eventsController =
      StreamController<Map<String, Object?>>.broadcast();
  final Completer<void> doneCompleter = Completer<void>();
  final List<Map<String, Object?>> sent = <Map<String, Object?>>[];

  @override
  Stream<Map<String, Object?>> get events => eventsController.stream;

  @override
  Future<void> get done => doneCompleter.future;

  @override
  void send(Map<String, Object?> payload) => sent.add(payload);

  @override
  void close([int? code]) {
    if (!doneCompleter.isCompleted) doneCompleter.complete();
  }

  void emit(Map<String, Object?> event) => eventsController.add(event);
}

ChatController _controller(_FakeTransport transport, {String selfId = ''}) {
  return ChatController(
    cache: InMemoryMessageCache(),
    transportFactory: (String url, String? token) async => transport,
  );
}

Map<String, Object?> _hello({required String role, String selfId = 'me'}) => <String, Object?>{
      't': 'hello',
      'serverTime': DateTime.now().millisecondsSinceEpoch,
      'self': <String, Object?>{'id': selfId, 'role': role},
      'members': <Object?>[
        <String, Object?>{'id': selfId, 'name': '我', 'role': role},
      ],
      'chat': <Object?>[],
    };

Map<String, Object?> _chatMessage(String id, String memberId, String text, int ts) =>
    <String, Object?>{
      't': 'chat',
      'id': id,
      'memberId': memberId,
      'name': '访客',
      'text': text,
      'ts': ts,
    };

void main() {
  group('聊天控制器：收发 / 未读 / 权限（FR-08 / AC-16 / FR-13）', () {
    test('非当前频道收到消息累计未读，打开后清零，总数同步', () async {
      final _FakeTransport t = _FakeTransport();
      final ChatController c = _controller(t);
      await c.attach(channelId: 'c1', wsUrl: 'wss://example/ws', selfId: 'me');
      t.emit(_hello(role: 'user'));

      t.emit(_chatMessage('m1', 'u1', '第一条', 1000));
      t.emit(_chatMessage('m2', 'u1', '第二条', 1001));
      await Future<void>.delayed(Duration.zero);
      expect(c.unreadCount('c1'), 2);
      expect(c.totalUnread, 2);

      c.markActiveChannel('c1');
      expect(c.unreadCount('c1'), 0);
      expect(c.totalUnread, 0);
      c.dispose();
    });

    test('自己发出的消息不计未读', () async {
      final _FakeTransport t = _FakeTransport();
      final ChatController c = _controller(t, selfId: 'me');
      await c.attach(channelId: 'c1', wsUrl: 'wss://example/ws', selfId: 'me');
      t.emit(_hello(role: 'user', selfId: 'me'));
      t.emit(_chatMessage('m1', 'me', '自己', 1000));
      await Future<void>.delayed(Duration.zero);
      expect(c.unreadCount('c1'), 0);
      expect(c.messages.single.isSelf, isTrue);
      c.dispose();
    });

    test('2000 字上限：空 / 2000 字放行，超限禁用发送并给中文原因', () {
      final _FakeTransport t = _FakeTransport();
      final ChatController c = _controller(t);
      expect(c.validationReason(''), contains('不能为空'));
      final String twoThousand = '阿' * AppConfig.maxMessageChars;
      expect(c.validationReason(twoThousand), isNull);
      final String over = '阿' * (AppConfig.maxMessageChars + 1);
      final String? reason = c.validationReason(over);
      expect(reason, isNotNull);
      expect(reason, contains('2000'));
      c.dispose();
    });

    test('管理员可踢人 / 禁言，非管理员上行被忽略', () async {
      final _FakeTransport adminT = _FakeTransport();
      final ChatController admin = _controller(adminT);
      await admin.attach(channelId: 'c1', wsUrl: 'wss://example/ws', selfId: 'me');
      adminT.emit(_hello(role: 'admin', selfId: 'me'));
      await Future<void>.delayed(Duration.zero);
      expect(admin.canAdmin, isTrue);
      admin.kickMember('u1');
      admin.muteMember('u1');
      expect(adminT.sent.where((Map<String, Object?> e) => e['t'] == 'kick'), hasLength(1));
      expect(adminT.sent.where((Map<String, Object?> e) => e['t'] == 'mute'), hasLength(1));
      admin.dispose();

      final _FakeTransport guestT = _FakeTransport();
      final ChatController guest = _controller(guestT);
      await guest.attach(channelId: 'c1', wsUrl: 'wss://example/ws', selfId: 'me');
      guestT.emit(_hello(role: 'guest', selfId: 'me'));
      await Future<void>.delayed(Duration.zero);
      expect(guest.canAdmin, isFalse);
      guest.kickMember('u1');
      guest.muteMember('u1');
      expect(guestT.sent, isEmpty);
      guest.dispose();
    });

    test('消息合并去重：同 id 不重复入列', () async {
      final _FakeTransport t = _FakeTransport();
      final ChatController c = _controller(t);
      await c.attach(channelId: 'c1', wsUrl: 'wss://example/ws', selfId: 'me');
      t.emit(_hello(role: 'user'));
      t.emit(_chatMessage('m1', 'u1', '重复', 1000));
      t.emit(_chatMessage('m1', 'u1', '重复', 1000));
      await Future<void>.delayed(Duration.zero);
      expect(c.messages.length, 1);
      c.dispose();
    });
  });

  group('成员模型：角色 / 禁言映射（FR-13 / AC-24）', () {
    test('角色文案与禁言状态正确映射', () {
      final RoomMember admin = RoomMember.fromWs(<String, Object?>{
        'id': 'a', 'name': '管理员', 'role': 'admin', 'mic': true,
      });
      final RoomMember user = RoomMember.fromWs(<String, Object?>{
        'id': 'u', 'name': '成员', 'role': 'user', 'mic': true,
      });
      final RoomMember guest = RoomMember.fromWs(<String, Object?>{
        'id': 'g', 'name': '游客', 'role': 'guest', 'mic': false,
      });
      expect(admin.roleLabel, '管理员');
      expect(user.roleLabel, '成员');
      expect(guest.roleLabel, '游客');
      expect(admin.isAdmin, isTrue);
      expect(guest.isGuest, isTrue);
      expect(guest.mic, isFalse);
    });
  });
}
