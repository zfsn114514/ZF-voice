/// 分块上传编排：创建/续传会话、按块计算摘要、断点续传与完成提交。
///
/// 5 GB 附件不会整体载入内存：每次最多读取一个分块（由服务端会话的
/// `chunkSize` 决定，默认 8 MiB，范围 1..16 MiB），逐块上传并在失败时按
/// 可重试错误重试同一块（块索引 + `X-Chunk-Sha256` 保证幂等）。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/features/control_plane/enums.dart';
import 'package:zfvoice_client/features/control_plane/host_data_client.dart';
import 'package:zfvoice_client/features/control_plane/models.dart';
import 'package:zfvoice_client/features/control_plane/requests.dart';
import 'package:zfvoice_client/features/control_plane/sha256.dart' as hashing;

/// 读取 `[start, endExclusive)` 字节区间；例如 `(int s, int e) => file.openRead(s, e)`。
typedef UploadRangeReader = Stream<List<int>> Function(int start, int endExclusive);

/// 上传进度回调：已上传字节数、总字节数与刚完成的分块索引。
typedef UploadProgressCallback = void Function(int uploadedBytes, int totalBytes, int chunkIndex);

/// 附件分块上传器。
///
/// 典型流程：
/// 1. 控制平面 `attachments.authorizeUpload` 获取 [UploadAuthorization]；
/// 2. 计算文件整体 `sha256Hex`（`sha256HexOfStream(file.openRead())`）；
/// 3. 构造 `HostDataClient.fromAuthorization(auth, attachmentToken: ...)`；
/// 4. 调用 [upload]；中断后再次调用并传入上次的 `uploadSessionId` 作为
///    `resumeSessionId`，只上传缺失分块。
class AttachmentUploader {
  AttachmentUploader(
    this._host, {
    this.maxChunkAttempts = 3,
    this.retryDelay = const Duration(milliseconds: 250),
  }) {
    if (maxChunkAttempts < 1) {
      throw ArgumentError.value(maxChunkAttempts, 'maxChunkAttempts', 'must be >= 1');
    }
  }

  final HostDataClient _host;

  /// 单个分块的最大尝试次数（含首次）；仅对网络/超时/限流/5xx 重试。
  final int maxChunkAttempts;

  /// 重试间隔基数（测试可传 [Duration.zero]）。
  final Duration retryDelay;

  /// 上传完整文件并提交；返回控制平面可引用的附件 ID。
  ///
  /// - [sha256Hex] 为整个文件的 SHA-256（64 位小写十六进制）；
  /// - [resumeSessionId] 非空时先查询会话的 `receivedChunkIndexes`，仅上传缺失分块；
  /// - [createIdempotencyKey]/[completeIdempotencyKey] 可显式指定以支持重试同一请求。
  Future<Result<UploadCompleteResult>> upload({
    required String filename,
    required String mimeType,
    required int totalBytes,
    required String sha256Hex,
    required UploadRangeReader openRange,
    String? resumeSessionId,
    String? createIdempotencyKey,
    String? completeIdempotencyKey,
    void Function(UploadSession session)? onSessionReady,
    UploadProgressCallback? onProgress,
  }) async {
    if (filename.isEmpty || filename.length > Contract.maxFileNameLength) {
      return _failure(
        ContractErrorCodes.validationError,
        'filename 长度必须在 1..${Contract.maxFileNameLength} 之间',
      );
    }
    if (!isMimeType(mimeType)) {
      return _failure(ContractErrorCodes.validationError, 'mimeType 不是合法的 MIME 类型');
    }
    if (totalBytes < 0 || totalBytes > Contract.maxAttachmentBytes) {
      return _failure(
        ContractErrorCodes.validationError,
        'totalBytes 必须在 0..${Contract.maxAttachmentBytes} 之间',
      );
    }
    if (!isSha256Hex(sha256Hex)) {
      return _failure(ContractErrorCodes.validationError, 'sha256Hex 必须是 64 位小写十六进制');
    }

    final Result<UploadSession> sessionResult = await _obtainSession(
      filename: filename,
      mimeType: mimeType,
      totalBytes: totalBytes,
      sha256Hex: sha256Hex,
      resumeSessionId: resumeSessionId,
      createIdempotencyKey: createIdempotencyKey,
    );
    final UploadSession? session = _valueOf(sessionResult);
    if (session == null) {
      return ResultFailure<UploadCompleteResult>(_errorOf(sessionResult)!);
    }

    final int chunkSize = session.chunkSize;
    if (chunkSize < Contract.minChunkBytes || chunkSize > Contract.maxChunkBytes) {
      return _failure(ContractErrorCodes.invalidResponse, '服务端返回的分块大小超出契约范围');
    }
    final int chunkCount =
        totalBytes == 0 ? 0 : (totalBytes + chunkSize - 1) ~/ chunkSize;
    if (chunkCount - 1 > Contract.maxChunkIndex) {
      return _failure(ContractErrorCodes.validationError, '文件分块数超过契约上限（597 块）');
    }

    onSessionReady?.call(session);

    final Set<int> received = session.receivedChunkIndexes.toSet();
    int uploadedBytes = session.uploadedBytes;

    for (int index = 0; index < chunkCount; index += 1) {
      if (received.contains(index)) {
        continue;
      }
      final int start = index * chunkSize;
      final int end = start + chunkSize < totalBytes ? start + chunkSize : totalBytes;
      final Uint8List bytes;
      try {
        bytes = await _readRange(openRange(start, end), end - start);
      } on Exception {
        return _failure(ContractErrorCodes.ioError, '读取待上传数据失败');
      }
      if (bytes.length != end - start) {
        return _failure(ContractErrorCodes.ioError, '上传数据源长度与声明不一致');
      }
      final String chunkSha256 = hashing.sha256Hex(bytes);

      final Result<UploadChunkResult> chunkResult = await _uploadChunkWithRetry(
        session.uploadSessionId,
        index,
        bytes,
        chunkSha256,
      );
      final UploadChunkResult? chunk = _valueOf(chunkResult);
      if (chunk == null) {
        return ResultFailure<UploadCompleteResult>(_errorOf(chunkResult)!);
      }
      uploadedBytes = chunk.uploadedBytes;
      onProgress?.call(uploadedBytes, totalBytes, index);
    }

    return _host.completeUpload(
      session.uploadSessionId,
      CompleteUploadRequest(
        totalBytes: totalBytes,
        sha256Hex: sha256Hex,
        filename: filename,
        mimeType: mimeType,
      ),
      idempotencyKey: completeIdempotencyKey,
    );
  }

  Future<Result<UploadSession>> _obtainSession({
    required String filename,
    required String mimeType,
    required int totalBytes,
    required String sha256Hex,
    required String? resumeSessionId,
    required String? createIdempotencyKey,
  }) async {
    if (resumeSessionId == null) {
      return _host.createUploadSession(
        CreateUploadSessionRequest(
          filename: filename,
          mimeType: mimeType,
          totalBytes: totalBytes,
          sha256Hex: sha256Hex,
        ),
        idempotencyKey: createIdempotencyKey,
      );
    }
    final Result<UploadSession> existing = await _host.getUploadSession(resumeSessionId);
    final UploadSession? session = _valueOf(existing);
    if (session == null) {
      return existing;
    }
    switch (session.status) {
      case UploadSessionStatus.active:
        break;
      case UploadSessionStatus.completed:
        return _failure(ContractErrorCodes.conflict, '上传会话已完成，不能续传');
      case UploadSessionStatus.expired:
        return _failure(ContractErrorCodes.expired, '上传会话已过期，请重新申请上传授权');
      case UploadSessionStatus.aborted:
        return _failure(ContractErrorCodes.conflict, '上传会话已中止');
      case UploadSessionStatus.unknown:
        return _failure(ContractErrorCodes.invalidResponse, '上传会话状态未知');
    }
    final int? sessionTotal = session.totalBytes;
    if (sessionTotal != null && sessionTotal != totalBytes) {
      return _failure(ContractErrorCodes.validationError, '续传会话的 totalBytes 与本次不一致');
    }
    return ResultSuccess<UploadSession>(session);
  }

  Future<Result<UploadChunkResult>> _uploadChunkWithRetry(
    String uploadSessionId,
    int chunkIndex,
    Uint8List bytes,
    String sha256Hex,
  ) async {
    Result<UploadChunkResult>? lastFailure;
    for (int attempt = 1; attempt <= maxChunkAttempts; attempt += 1) {
      final Result<UploadChunkResult> result = await _host.uploadChunk(
        uploadSessionId,
        chunkIndex,
        bytes,
        sha256Hex: sha256Hex,
      );
      if (result is ResultSuccess<UploadChunkResult>) {
        return result;
      }
      lastFailure = result;
      final bool retryable = result is ResultFailure<UploadChunkResult> &&
          _isRetryable(result.error);
      if (!retryable || attempt == maxChunkAttempts) {
        break;
      }
      if (retryDelay > Duration.zero) {
        await Future<void>.delayed(retryDelay * attempt);
      }
    }
    return lastFailure!;
  }

  static bool _isRetryable(AppError error) {
    if (error.code == ContractErrorCodes.networkError) {
      return true;
    }
    final int? status = error is ApiFailure ? error.statusCode : null;
    if (status == null) {
      return false;
    }
    return status == 408 || status == 429 || status >= 500;
  }

  static Future<Uint8List> _readRange(Stream<List<int>> stream, int expectedLength) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    await for (final List<int> chunk in stream) {
      builder.add(chunk);
      if (builder.length > expectedLength) {
        throw StateError('数据源返回的字节数超过请求区间');
      }
    }
    return builder.takeBytes();
  }

  static Future<Result<T>> _failure<T>(String code, String message) {
    return Future<Result<T>>.value(ResultFailure<T>(ApiFailure(code: code, message: message)));
  }

  static T? _valueOf<T>(Result<T> result) => result is ResultSuccess<T> ? result.value : null;

  static AppError? _errorOf<T>(Result<T> result) =>
      result is ResultFailure<T> ? result.error : null;
}
