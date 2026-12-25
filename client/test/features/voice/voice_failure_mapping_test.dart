/// 连接失败分类与脱敏文案测试。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:zfvoice_client/features/voice/voice_failure_mapping.dart';
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';

class _FakeNetworkError implements Exception {
  _FakeNetworkError(this.text);

  final String text;

  @override
  String toString() => text;
}

void main() {
  group('classifyConnectFailure', () {
    test('鉴权拒绝、超时与信令内部错误可区分', () {
      expect(
        classifyConnectFailure(lk.ConnectException(
          'unauthorized',
          reason: lk.ConnectionErrorReason.NotAllowed,
          statusCode: 401,
        )),
        VoiceFailureKind.authorization,
      );
      expect(
        classifyConnectFailure(lk.ConnectException(
          'timeout',
          reason: lk.ConnectionErrorReason.Timeout,
        )),
        VoiceFailureKind.timeout,
      );
      expect(
        classifyConnectFailure(lk.ConnectException(
          'internal',
          reason: lk.ConnectionErrorReason.InternalError,
        )),
        VoiceFailureKind.signaling,
      );
      expect(
        classifyConnectFailure(lk.ConnectException(
          'server error',
          reason: lk.ConnectionErrorReason.InternalError,
          statusCode: 503,
        )),
        VoiceFailureKind.signaling,
      );
    });

    test('媒体连通与 TLS 失败可区分', () {
      expect(
        classifyConnectFailure(lk.MediaConnectException()),
        VoiceFailureKind.media,
      );
      expect(
        classifyConnectFailure(lk.TrackCreateException('no mic')),
        VoiceFailureKind.media,
      );
      expect(
        classifyConnectFailure(_FakeNetworkError(
          'HandshakeException: CERTIFICATE_VERIFY_FAILED',
        )),
        VoiceFailureKind.tls,
      );
    });

    test('DNS/套接字错误归为服务器发现失败', () {
      expect(
        classifyConnectFailure(_FakeNetworkError(
          'SocketException: Failed host lookup: voice.example.com',
        )),
        VoiceFailureKind.discovery,
      );
    });

    test('未知错误回退为内部错误', () {
      expect(
        classifyConnectFailure(_FakeNetworkError('boom')),
        VoiceFailureKind.internal,
      );
    });
  });

  group('describeVoiceFailure', () {
    test('文案包含分类与建议，且脱敏令牌', () {
      final String text = describeVoiceFailure(_FakeNetworkError(
        'connect failed token=super-secret-value',
        ),
      );

      expect(text, contains('语音连接出错'));
      expect(text, contains('请重试'));
      expect(text, isNot(contains('super-secret-value')));
    });

    test('网关自身的中文文案直接展示，不叠加前缀', () {
      final String text = describeVoiceFailure(
        VoiceGatewayFailure(VoiceFailureKind.media, '媒体端口不可达'),
        kind: VoiceFailureKind.media,
      );

      expect(text, '媒体端口不可达');
    });

    test('超长详情被截断', () {
      final String text = describeVoiceFailure(
        _FakeNetworkError('x' * 500),
      );

      expect(text.length, lessThan(500));
      expect(text, contains('…'));
    });
  });
}