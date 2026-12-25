import 'package:zfvoice_client/core/errors.dart';

/// 不抛异常的显式结果类型：[ResultSuccess] 或 [ResultFailure]。
sealed class Result<T> {
  const Result();

  R when<R>({
    required R Function(T value) success,
    required R Function(AppError error) failure,
  });

  R fold<R>(
    R Function(AppError error) onFailure,
    R Function(T value) onSuccess,
  ) =>
      when(success: onSuccess, failure: onFailure);

  Result<U> map<U>(U Function(T value) transform) => when(
        success: (T value) => ResultSuccess<U>(transform(value)),
        failure: (AppError error) => ResultFailure<U>(error),
      );

  bool get isSuccess => when(success: (_) => true, failure: (_) => false);

  T? get valueOrNull => when(success: (T value) => value, failure: (_) => null);
}

final class ResultSuccess<T> extends Result<T> {
  const ResultSuccess(this.value);

  final T value;

  @override
  R when<R>({
    required R Function(T value) success,
    required R Function(AppError error) failure,
  }) =>
      success(value);

  @override
  String toString() => 'ResultSuccess($value)';
}

final class ResultFailure<T> extends Result<T> {
  const ResultFailure(this.error);

  final AppError error;

  @override
  R when<R>({
    required R Function(T value) success,
    required R Function(AppError error) failure,
  }) =>
      failure(error);

  @override
  String toString() => 'ResultFailure(${error.toString()})';
}
