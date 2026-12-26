/// 更新检查：GitHub Releases 解析、资产挑选与错误路径。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/update/update_checker.dart';

import '../control_plane/test_support.dart';

Map<String, Object?> releaseBody({
  String tag = 'v0.2.0',
  List<Map<String, Object?>>? assets,
}) {
  return <String, Object?>{
    'tag_name': tag,
    'html_url': 'https://github.com/zfsn114514/ZF-voice/releases/tag/$tag',
    'body': '本次更新：直播观看与聊天体验改进。',
    'published_at': '2026-12-26T08:00:00Z',
    'assets': assets ??
        <Map<String, Object?>>[
          <String, Object?>{
            'name': 'ZFVoice-0.2.0-windows-x64.zip',
            'browser_download_url':
                'https://github.com/zfsn114514/ZF-voice/releases/download/$tag/ZFVoice-0.2.0-windows-x64.zip',
            'size': 98765432,
            'digest': 'sha256:abc123',
          },
          <String, Object?>{
            'name': 'zfvoice-0.2.0-android.apk',
            'browser_download_url':
                'https://github.com/zfsn114514/ZF-voice/releases/download/$tag/zfvoice-0.2.0-android.apk',
            'size': 123456789,
          },
        ],
  };
}

ApiHttpResponse jsonBody(Object? body) {
  return ApiHttpResponse(
    statusCode: 200,
    headers: const <String, String>{'content-type': 'application/json'},
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );
}

UpdateChecker checkerFor(
  Map<String, Object?> body, {
  int statusCode = 200,
  String currentVersion = '0.1.0',
  String platformHint = 'windows',
  void Function(ApiHttpRequest request)? onRequest,
}) {
  final FakeTransport transport = FakeTransport(
    onSend: (ApiHttpRequest request) {
      onRequest?.call(request);
      if (statusCode != 200) {
        return ApiHttpResponse(
          statusCode: statusCode,
          headers: const <String, String>{},
          bodyBytes: Uint8List.fromList(utf8.encode('{}')),
        );
      }
      return jsonBody(body);
    },
  );
  return UpdateChecker(
    transport: transport,
    currentVersion: currentVersion,
    platformHint: platformHint,
  );
}

void main() {
  group('UpdateChecker', () {
    test('发现新版本时挑选平台安装包并给出摘要', () async {
      ApiHttpRequest? captured;
      final UpdateChecker checker = checkerFor(
        releaseBody(),
        onRequest: (ApiHttpRequest request) => captured = request,
      );

      final UpdateCheckResult? result = await checker.check();

      expect(result, isNotNull);
      expect(result!.hasUpdate, isTrue);
      expect(result.latestVersion, '0.2.0');
      expect(result.compatible, isTrue);
      expect(result.assetHint?.name, 'ZFVoice-0.2.0-windows-x64.zip');
      expect(result.assetHint?.sha256, 'abc123');
      expect(result.assetHint?.sizeBytes, 98765432);
      expect(result.releaseNotes, contains('直播观看'));
      expect(checker.errorText, isNull);
      expect(checker.checkedAt, isNotNull);
      expect(captured?.uri.toString(),
          'https://api.github.com/repos/zfsn114514/ZF-voice/releases/latest');
      expect(captured?.headers['accept'], 'application/vnd.github+json');
    });

    test('同版本或更低版本视为已是最新', () async {
      final UpdateChecker same = checkerFor(releaseBody(tag: 'v0.1.0'));
      expect((await same.check())?.hasUpdate, isFalse);

      final UpdateChecker older = checkerFor(releaseBody(tag: 'v0.0.9'));
      expect((await older.check())?.hasUpdate, isFalse);
    });

    test('主版本不同标记为不兼容', () async {
      final UpdateChecker checker = checkerFor(releaseBody(tag: 'v1.0.0'));
      final UpdateCheckResult? result = await checker.check();
      expect(result?.compatible, isFalse);
      expect(result?.hasUpdate, isTrue);
    });

    test('缺少平台安装包时回退到首个可安装资产', () async {
      final UpdateChecker checker = checkerFor(
        releaseBody(
          assets: <Map<String, Object?>>[
            <String, Object?>{
              'name': 'checksums.txt',
              'browser_download_url': 'https://example.com/checksums.txt',
              'size': 10,
            },
          ],
        ),
        platformHint: 'android',
      );
      final UpdateCheckResult? result = await checker.check();
      expect(result?.assetHint, isNull, reason: '没有安装包时不伪造下载目标');
    });

    test('HTTP 错误与畸形载荷写入可展示错误', () async {
      final UpdateChecker notFound = checkerFor(<String, Object?>{}, statusCode: 404);
      expect(await notFound.check(), isNull);
      expect(notFound.errorText, contains('暂无发布版本'));

      final UpdateChecker broken = checkerFor(<String, Object?>{'tag_name': 'nightly'});
      expect(await broken.check(), isNull);
      expect(broken.errorText, contains('版本号'));

      final UpdateChecker serverError =
          checkerFor(<String, Object?>{}, statusCode: 502);
      expect(await serverError.check(), isNull);
      expect(serverError.errorText, contains('502'));
    });
  });
}