import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/logging.dart';

void main() {
  group('redactSensitive', () {
    test('redacts keys, tokens, passwords and bearer headers', () {
      const String raw = 'Authorization: Bearer abc.def-123 '
          'token=SUPER_SECRET_001 api_key="sk-live-999" '
          'password=myPass session=deadbeef cookie=abcd';
      final String cleaned = redactSensitive(raw);

      expect(cleaned, isNot(contains('abc.def-123')));
      expect(cleaned, isNot(contains('SUPER_SECRET_001')));
      expect(cleaned, isNot(contains('sk-live-999')));
      expect(cleaned, isNot(contains('myPass')));
      expect(cleaned, isNot(contains('deadbeef')));
      expect(cleaned, contains('[REDACTED]'));
    });

    test('keeps benign messages intact', () {
      expect(redactSensitive('status actions accept no parameters'),
          'status actions accept no parameters');
    });
  });

  group('AppError / ApiFailure', () {
    test('safeMessage never exposes cause', () {
      const AppError error = AppError(
        code: 'ipc_failed',
        message: 'token=leaked_value',
        cause: 'raw DPAPI secret',
      );
      expect(error.safeMessage, 'token=[REDACTED]');
      expect(error.toString(), 'ipc_failed: token=[REDACTED]');
      expect(error.toString(), isNot(contains('raw DPAPI secret')));
    });

    test('fromUnknown sanitizes arbitrary exceptions', () {
      final AppError error = AppError.fromUnknown(
        Exception('secret=abc123'),
      );
      expect(error.code, 'unexpected_error');
      expect(error.message, '发生未知错误，请稍后重试');
      expect(error.cause, isNull);
    });

    test('fromUnknown preserves existing AppError', () {
      const AppError original = AppError(code: 'bad_request', message: 'bad');
      expect(AppError.fromUnknown(original), same(original));
    });

    test('maps HTTP status codes to sanitized codes', () {
      expect(ApiFailure.fromHttpStatus(400).code, 'bad_request');
      expect(ApiFailure.fromHttpStatus(401).code, 'unauthorized');
      expect(ApiFailure.fromHttpStatus(403).code, 'forbidden');
      expect(ApiFailure.fromHttpStatus(404).code, 'not_found');
      expect(ApiFailure.fromHttpStatus(429).code, 'rate_limited');
      expect(ApiFailure.fromHttpStatus(503).code, 'server_error');
      expect(ApiFailure.fromHttpStatus(418).code, 'http_error');
      expect(() => ApiFailure.fromHttpStatus(200), throwsArgumentError);
    });

    test('fromHttpStatus redacts message', () {
      final ApiFailure failure = ApiFailure.fromHttpStatus(
        500,
        message: 'secret=do_not_log',
      );
      expect(failure.safeMessage, 'secret=[REDACTED]');
      expect(failure.statusCode, 500);
    });

    test('tryFromJson parses sanitized failure payload', () {
      final ApiFailure? failure = ApiFailure.tryFromJson(<String, Object?>{
        'code': 'forbidden',
        'message': 'Bearer xyz123',
        'status_code': 403,
      });
      expect(failure, isNotNull);
      expect(failure!.code, 'forbidden');
      expect(failure.safeMessage, 'Bearer [REDACTED]');
      expect(failure.statusCode, 403);
      expect(ApiFailure.tryFromJson(<String, Object?>{}), isNull);
      expect(ApiFailure.tryFromJson('not a map'), isNull);
    });
  });

  group('SafeLog', () {
    test('format redacts error message and never includes cause', () {
      const AppError error = AppError(
        code: 'forbidden',
        message: 'api_key=ABCDEF',
        cause: 'internal stack with secret',
      );
      final String line = SafeLog.format('host.status', error);
      expect(line, '[host.status] forbidden: api_key=[REDACTED]');
      expect(line, isNot(contains('internal stack with secret')));
    });

    test('format uses generic text for unknown exceptions', () {
      final String line = SafeLog.format('ipc', Exception('secret=999'));
      expect(line, '[ipc] unexpected_error: 诊断信息已脱敏');
      expect(line, isNot(contains('999')));
    });
  });
}
