import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';

void main() {
  test('ResultSuccess exposes value and folds through success branch', () {
    const Result<int> result = ResultSuccess<int>(42);

    expect(result.isSuccess, isTrue);
    expect(result.valueOrNull, 42);
    expect(
      result.fold((AppError e) => -1, (int v) => v + 1),
      43,
    );
    expect(
      result.map((int v) => 'value=$v').valueOrNull,
      'value=42',
    );
  });

  test('ResultFailure exposes error and propagates through map', () {
    const AppError error = AppError(code: 'forbidden', message: '拒绝访问');
    const Result<int> result = ResultFailure<int>(error);

    expect(result.isSuccess, isFalse);
    expect(result.valueOrNull, isNull);
    expect(
      result.fold((AppError e) => e.code, (int v) => 'ok'),
      'forbidden',
    );
    final Result<String> mapped = result.map((int v) => 'unused');
    expect(mapped.when(success: (_) => 'ok', failure: (AppError e) => e.code),
        'forbidden');
  });
}
