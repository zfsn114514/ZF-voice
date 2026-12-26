import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/config.dart';
import 'package:zfvoice_client/features/live/live_policy.dart';

void main() {
  group('直播观众软上限 20（任务 36/37 / AC-19）', () {
    test('19 人不提示，20 人到达软上限给出提示', () {
      expect(LivePolicy.isAtLimit(19), isFalse);
      expect(LivePolicy.viewerLimitHint(19), isNull);
      expect(LivePolicy.isAtLimit(20), isTrue);
      expect(LivePolicy.viewerLimitHint(20), contains('20 人上限'));
      expect(LivePolicy.viewerSoftLimit, AppConfig.liveViewerSoftLimit);
    });

    test('默认推流规格为 720p30 / 2500kbps / Opus 64k', () {
      expect(LivePolicy.defaultWidth, 1280);
      expect(LivePolicy.defaultHeight, 720);
      expect(LivePolicy.defaultFps, 30);
      expect(LivePolicy.defaultVideoBitrate, 2500 * 1000);
      expect(LivePolicy.defaultAudioBitrate, 64 * 1000);
    });

    test('可选档位含 1080p30 / 4000kbps，默认 720p30', () {
      expect(LivePolicy.qualities.first.width, 1280);
      final LiveQuality high = LivePolicy.qualities
          .firstWhere((LiveQuality q) => q.key == '1080p30');
      expect(high.height, 1080);
      expect(high.videoBitrate, 4000 * 1000);
      expect(LivePolicy.defaultQuality.key, '720p30');
    });

    test('心跳 30 秒一档，连续失败 3 次触发自动结束', () {
      expect(LivePolicy.heartbeatInterval, const Duration(seconds: 30));
      expect(LivePolicy.maxHeartbeatFailures, 3);
    });

    test('标题校验：必填、24 字以内、不含尖括号', () {
      expect(LivePolicy.validateTitle(''), isNotNull);
      expect(LivePolicy.validateTitle('   '), isNotNull);
      expect(LivePolicy.validateTitle('a' * 25), isNotNull);
      expect(LivePolicy.validateTitle('<x>'), isNotNull);
      expect(LivePolicy.validateTitle('正常标题'), isNull);
    });
  });
}
