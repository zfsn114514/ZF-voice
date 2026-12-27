/// 直播推流会话测试：摄像头不可用时自动降级屏幕共享，并留下明示提示（不静默）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/live/live_media_session.dart';

class _StubPublishSession extends LivePublishSession {
  _StubPublishSession();

  int cameraCalls = 0;
  int screenCalls = 0;
  Object? cameraError;
  Object? screenError;

  @override
  Future<void> publishCameraTrack() async {
    cameraCalls += 1;
    if (cameraError != null) throw cameraError!;
  }

  @override
  Future<void> publishScreenTrack(LiveQualitySpec spec) async {
    screenCalls += 1;
    if (screenError != null) throw screenError!;
  }
}

const LiveQualitySpec _spec = LiveQualitySpec(
  width: 1280,
  height: 720,
  fps: 30,
  videoBitrate: 2500000,
  audioBitrate: 128000,
);

void main() {
  group('LivePublishSession 视频源降级', () {
    test('摄像头可用：走摄像头，不触碰屏幕共享，无降级提示', () async {
      final _StubPublishSession session = _StubPublishSession();

      await session.publishVideo(spec: _spec);

      expect(session.cameraCalls, 1);
      expect(session.screenCalls, 0);
      expect(session.source, LivePublishSource.camera);
      expect(session.videoPublished, isTrue);
      expect(session.notice, isNull);
      session.dispose();
    });

    test('摄像头不可用：自动降级屏幕共享，并给出明示提示', () async {
      final _StubPublishSession session = _StubPublishSession()
        ..cameraError = Exception('no camera');

      await session.publishVideo(spec: _spec);

      expect(session.cameraCalls, 1);
      expect(session.screenCalls, 1);
      expect(session.source, LivePublishSource.screen);
      expect(session.videoPublished, isTrue);
      expect(session.notice, contains('摄像头'));
      session.dispose();
    });

    test('摄像头与屏幕共享都失败：错误向上抛出，不标记视频已发布', () async {
      final _StubPublishSession session = _StubPublishSession()
        ..cameraError = Exception('no camera')
        ..screenError = Exception('no screen');

      await expectLater(session.publishVideo(spec: _spec), throwsException);

      expect(session.cameraCalls, 1);
      expect(session.screenCalls, 1);
      expect(session.videoPublished, isFalse);
      session.dispose();
    });
  });
}

