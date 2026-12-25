/// 连接错误分类：把 LiveKit/WebRTC 异常映射为可解释的 [VoiceFailureKind]。
///
/// 目标（D-01 验收）：发现、鉴权、TLS、信令与媒体连通性问题必须可区分，
/// 且展示文本经过脱敏、长度受限，绝不包含 Token。
library;

import 'package:livekit_client/livekit_client.dart' as lk;

import 'package:zfvoice_client/core/errors.dart' show redactSensitive;
import 'package:zfvoice_client/features/voice/voice_gateway.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';

/// 展示给用户的原始错误详情上限（字符）。
const int maxVoiceFailureDetailLength = 160;

/// 判断连接失败类别。
VoiceFailureKind classifyConnectFailure(Object error) {
  if (error is VoiceGatewayFailure) {
    return error.kind;
  }
  final String raw = _rawMessage(error);
  final String text = '${error.runtimeType} $raw'.toLowerCase();
  if (_looksLikeTls(text)) {
    return VoiceFailureKind.tls;
  }
  if (error is lk.ConnectException) {
    if (error.statusCode == 401 || error.statusCode == 403) {
      return VoiceFailureKind.authorization;
    }
    if (error.statusCode >= 500) {
      return VoiceFailureKind.signaling;
    }
    switch (error.reason) {
      case lk.ConnectionErrorReason.NotAllowed:
        return VoiceFailureKind.authorization;
      case lk.ConnectionErrorReason.Timeout:
        return VoiceFailureKind.timeout;
      case lk.ConnectionErrorReason.InternalError:
        return VoiceFailureKind.signaling;
    }
  }
  if (error is lk.MediaConnectException || error is lk.NegotiationError) {
    return VoiceFailureKind.media;
  }
  if (error is lk.TrackCreateException || error is lk.TrackPublishException) {
    return VoiceFailureKind.media;
  }
  if (error is lk.TimeoutException) {
    return VoiceFailureKind.timeout;
  }
  if (_looksLikeDiscovery(text)) {
    return VoiceFailureKind.discovery;
  }
  return VoiceFailureKind.internal;
}

/// 生成可展示的失败文案：分类 + 脱敏详情 + 下一步建议。
///
/// 网关自身抛出的 [VoiceGatewayFailure] 已经使用面向用户的中文文案，
/// 直接返回，避免叠加两层前缀。
String describeVoiceFailure(Object error, {VoiceFailureKind? kind}) {
  if (error is VoiceGatewayFailure) {
    return error.message;
  }
  final VoiceFailureKind effective = kind ?? classifyConnectFailure(error);
  final String detail = _sanitize(_rawMessage(error));
  final String hint = effective.hint;
  if (detail.isEmpty) {
    return '${effective.label}：$hint';
  }
  final String clipped = detail.length <= maxVoiceFailureDetailLength
      ? detail
      : '${detail.substring(0, maxVoiceFailureDetailLength)}…';
  return '${effective.label}：$clipped\n$hint';
}

String _rawMessage(Object error) {
  if (error is lk.LiveKitException) {
    return error.message;
  }
  return error.toString();
}

String _sanitize(String input) {
  return redactSensitive(input).replaceAll(RegExp(r'\s+'), ' ').trim();
}

bool _looksLikeTls(String text) {
  return text.contains('handshake') ||
      text.contains('certificate') ||
      text.contains('tls') ||
      text.contains('ssl');
}

bool _looksLikeDiscovery(String text) {
  return text.contains('failed host lookup') ||
      text.contains('socketexception') ||
      text.contains('websocketexception') ||
      text.contains('connection refused') ||
      text.contains('network is unreachable');
}