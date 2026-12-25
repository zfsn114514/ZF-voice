import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/control_plane/error_envelope.dart';

import 'test_support.dart';

List<int> _encode(Object? value) => utf8.encode(jsonEncode(value));

void main() {
  group('apiFailureFromEnvelope', () {
    test('解析规范错误信封（error.example.json）', () {
      final List<int> body = utf8.encode(jsonEncode(loadExampleJson('error')));
      final ApiFailure failure = apiFailureFromEnvelope(
        statusCode: 403,
        bodyBytes: body,
        headers: const <String, String>{
          'x-request-id': '019a0000-0000-7000-8000-000000000001',
          'content-type': 'application/json',
        },
      );
      expect(failure.code, 'forbidden');
      expect(failure.message, 'server-scoped permission denied');
      expect(failure.statusCode, 403);
      expect(failure.details, <String, Object?>{'requiredRole': 'owner'});
      expect(failure.requestId, '019a0000-0000-7000-8000-000000000001');
      expect(failure.retryAfterSeconds, isNull);
    });

    test('429 解析 Retry-After 与限流头；非 429 忽略 Retry-After', () {
      final ApiFailure limited = apiFailureFromEnvelope(
        statusCode: 429,
        bodyBytes: _encode(<String, Object?>{
          'error': <String, Object?>{
            'code': 'rate_limited',
            'message': 'too many requests',
            'requestId': '019a0000-0000-7000-8000-0000000000aa',
          },
        }),
        headers: const <String, String>{
          'retry-after': '30',
          'x-ratelimit-limit': '120',
          'x-ratelimit-remaining': '0',
          'x-ratelimit-reset': '1790000000',
        },
      );
      expect(limited.code, 'rate_limited');
      expect(limited.retryAfterSeconds, 30);
      expect(limited.requestId, '019a0000-0000-7000-8000-0000000000aa');
      expect(limited.details, isEmpty);

      final ApiFailure other = apiFailureFromEnvelope(
        statusCode: 503,
        bodyBytes: _encode(<String, Object?>{
          'error': <String, Object?>{'code': 'service_unavailable', 'message': 'busy'},
        }),
        headers: const <String, String>{'retry-after': '30'},
      );
      expect(other.code, 'service_unavailable');
      expect(other.retryAfterSeconds, isNull);

      // 非法 Retry-After 视为缺失。
      final ApiFailure badRetry = apiFailureFromEnvelope(
        statusCode: 429,
        bodyBytes: const <int>[],
        headers: const <String, String>{'retry-after': 'soon'},
      );
      expect(badRetry.code, 'rate_limited');
      expect(badRetry.retryAfterSeconds, isNull);
    });

    test('requestId 缺失或非 UUIDv7 时回退到 X-Request-Id 响应头', () {
      final ApiFailure failure = apiFailureFromEnvelope(
        statusCode: 404,
        bodyBytes: _encode(<String, Object?>{
          'error': <String, Object?>{'code': 'not_found', 'message': 'gone', 'requestId': 'nope'},
        }),
        headers: const <String, String>{'x-request-id': '019a0000-0000-7000-8000-0000000000bb'},
      );
      expect(failure.code, 'not_found');
      expect(failure.requestId, '019a0000-0000-7000-8000-0000000000bb');
    });

    test('未知但格式合法的错误码原样保留（前向兼容）', () {
      final ApiFailure future = apiFailureFromEnvelope(
        statusCode: 418,
        bodyBytes: _encode(<String, Object?>{
          'error': <String, Object?>{'code': 'future_error_code', 'message': 'new code'},
        }),
        headers: const <String, String>{},
      );
      expect(future.code, 'future_error_code');
      expect(future.message, 'new code');

      final ApiFailure malformed = apiFailureFromEnvelope(
        statusCode: 418,
        bodyBytes: _encode(<String, Object?>{
          'error': <String, Object?>{'code': 'Not A Code!', 'message': 'x'},
        }),
        headers: const <String, String>{},
      );
      expect(malformed.code, 'http_error');
    });

    test('正文不是信封时按 HTTP 状态码回退并保留响应头信息', () {
      final ApiFailure html = apiFailureFromEnvelope(
        statusCode: 502,
        bodyBytes: utf8.encode('<html>Bad Gateway</html>'),
        headers: const <String, String>{'x-request-id': '019a0000-0000-7000-8000-0000000000cc'},
      );
      expect(html.code, 'server_error');
      expect(html.statusCode, 502);
      expect(html.message, '服务暂时不可用');
      expect(html.requestId, '019a0000-0000-7000-8000-0000000000cc');

      final ApiFailure flat = apiFailureFromEnvelope(
        statusCode: 400,
        bodyBytes: _encode(<String, Object?>{'code': 'validation_error', 'message': 'flat'}),
        headers: const <String, String>{},
      );
      expect(flat.code, 'bad_request');

      final ApiFailure empty = apiFailureFromEnvelope(
        statusCode: 401,
        bodyBytes: const <int>[],
        headers: const <String, String>{},
      );
      expect(empty.code, 'unauthorized');
      expect(empty.message, '需要重新登录');
      expect(empty.requestId, isNull);
      expect(empty.details, isEmpty);
    });

    test('统一脱敏消息与 details，丢弃非标量条目', () {
      final ApiFailure failure = apiFailureFromEnvelope(
        statusCode: 403,
        bodyBytes: _encode(<String, Object?>{
          'error': <String, Object?>{
            'code': 'forbidden',
            'message': 'denied token=super-secret-value',
            'details': <String, Object?>{
              'requiredRole': 'owner',
              'echo': 'password=hunter2',
              'count': 3,
              'flag': true,
              'empty': null,
              'nested': <String, Object?>{'a': 1},
              'list': <Object?>[1, 2],
            },
          },
        }),
        headers: const <String, String>{},
      );
      expect(failure.message, isNot(contains('super-secret-value')));
      expect(failure.message, 'denied token=[REDACTED]');
      expect(failure.details['requiredRole'], 'owner');
      expect(failure.details['echo'], 'password=[REDACTED]');
      expect(failure.details['count'], 3);
      expect(failure.details['flag'], true);
      expect(failure.details.containsKey('empty'), isTrue);
      expect(failure.details['empty'], isNull);
      expect(failure.details.containsKey('nested'), isFalse);
      expect(failure.details.containsKey('list'), isFalse);
      expect(failure.safeMessage, failure.message);
    });

    test('details 条目数与消息长度有上限', () {
      final Map<String, Object?> details = <String, Object?>{};
      for (int i = 0; i < 40; i += 1) {
        details['k$i'] = i;
      }
      final ApiFailure failure = apiFailureFromEnvelope(
        statusCode: 400,
        bodyBytes: _encode(<String, Object?>{
          'error': <String, Object?>{
            'code': 'validation_error',
            'message': 'x' * 2000,
            'details': details,
          },
        }),
        headers: const <String, String>{},
      );
      expect(failure.message.length, 512);
      expect(failure.details.length, 32);
    });
  });

  group('ResponseMeta', () {
    test('大小写不敏感解析全部契约响应头', () {
      final ResponseMeta meta = ResponseMeta.fromHeaders(const <String, String>{
        'X-Request-Id': '019a0000-0000-7000-8000-0000000000dd',
        'X-Protocol-Version': '1',
        'X-RateLimit-Limit': '120',
        'X-RateLimit-Remaining': '119',
        'X-RateLimit-Reset': '1790000000',
        'Retry-After': '12',
        'Idempotency-Replayed': 'TRUE',
      });
      expect(meta.requestId, '019a0000-0000-7000-8000-0000000000dd');
      expect(meta.protocolVersion, 1);
      expect(meta.rateLimitLimit, 120);
      expect(meta.rateLimitRemaining, 119);
      expect(meta.rateLimitReset, 1790000000);
      expect(meta.retryAfterSeconds, 12);
      expect(meta.idempotencyReplayed, isTrue);
    });

    test('空值/非法数值映射为 null 且重放默认 false', () {
      final ResponseMeta meta = ResponseMeta.fromHeaders(const <String, String>{
        'x-request-id': '',
        'x-protocol-version': 'one',
        'x-ratelimit-limit': '-',
        'retry-after': '-1',
      });
      expect(meta.requestId, isNull);
      expect(meta.protocolVersion, isNull);
      expect(meta.rateLimitLimit, isNull);
      expect(meta.retryAfterSeconds, isNull);
      expect(meta.idempotencyReplayed, isFalse);
      expect(ResponseMeta.fromHeaders(const <String, String>{}).rateLimitRemaining, isNull);
    });
  });

  group('传输异常映射', () {
    test('每类 ApiTransportException 映射为脱敏本地错误码', () {
      expect(
        apiFailureFromTransport(const ApiTransportException(ApiTransportErrorKind.network)).code,
        'network_error',
      );
      expect(
        apiFailureFromTransport(const ApiTransportException(ApiTransportErrorKind.timeout)).code,
        'network_error',
      );
      expect(
        apiFailureFromTransport(const ApiTransportException(ApiTransportErrorKind.tls)).code,
        'network_error',
      );
      expect(
        apiFailureFromTransport(const ApiTransportException(ApiTransportErrorKind.protocol)).code,
        'invalid_response',
      );
      expect(
        apiFailureFromTransport(const ApiTransportException(ApiTransportErrorKind.responseTooLarge))
            .code,
        'invalid_response',
      );
      final ApiFailure failure = apiFailureFromTransport(
        ApiTransportException(ApiTransportErrorKind.network, cause: StateError('Bearer secret-token')),
      );
      expect(failure.message, isNot(contains('secret-token')));
      expect(failure.statusCode, isNull);
      expect(failure.requestId, isNull);
      expect(failure.toString(), isNot(contains('StateError')));
    });
  });
}
