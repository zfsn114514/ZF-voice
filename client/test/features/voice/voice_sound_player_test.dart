/// 提示音归约测试：首次快照、重连恢复与开关行为。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/voice/voice_sound_player.dart';

class _CountingSoundPlayer implements VoiceSoundPlayer {
  int joins = 0;
  int leaves = 0;
  bool disposed = false;

  @override
  Future<void> playJoin() async {
    joins += 1;
  }

  @override
  Future<void> playLeave() async {
    leaves += 1;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

void main() {
  group('VoicePresenceSoundTracker', () {
    late _CountingSoundPlayer player;
    late VoicePresenceSoundTracker tracker;

    setUp(() {
      player = _CountingSoundPlayer();
      tracker = VoicePresenceSoundTracker(player);
    });

    void update(
      Iterable<String> remote, {
      bool inRoom = true,
      bool reconnecting = false,
      bool enabled = true,
    }) {
      tracker.update(
        inRoom: inRoom,
        reconnecting: reconnecting,
        remoteIdentities: remote,
        soundsEnabled: enabled,
      );
    }

    test('首次快照只建立基线，不播放提示音', () {
      update(<String>['remote-1', 'remote-2']);
      expect(player.joins, 0);
      expect(player.leaves, 0);
    });

    test('成员加入与离开分别播放一次', () {
      update(<String>['remote-1']);
      update(<String>['remote-1', 'remote-2']);
      expect(player.joins, 1);
      expect(player.leaves, 0);

      update(<String>['remote-2']);
      expect(player.leaves, 1);
    });

    test('关闭提示音仍更新基线，重新开启后不补播', () {
      update(<String>['remote-1']);
      update(<String>['remote-1', 'remote-2'], enabled: false);
      expect(player.joins, 0);

      update(<String>['remote-1', 'remote-2']);
      expect(player.joins, 0);

      update(<String>['remote-1', 'remote-2', 'remote-3']);
      expect(player.joins, 1);
    });

    test('重连恢复的成员变化不误播', () {
      update(<String>['remote-1']);
      update(<String>['remote-1'], reconnecting: true);
      update(<String>['remote-1', 'remote-2']);
      expect(player.joins, 0);

      update(<String>['remote-1', 'remote-2', 'remote-3']);
      expect(player.joins, 1);
    });

    test('离开房间后重新加入，首个快照重新建立基线', () {
      update(<String>['remote-1']);
      update(<String>[], inRoom: false);
      update(<String>['remote-1', 'remote-2']);
      expect(player.joins, 0);
      expect(player.leaves, 0);
    });
  });
}