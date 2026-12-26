/// 浏览器打开器：只接受 http/https，并按平台调用系统命令。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/url_opener.dart';

void main() {
  test('Windows 通过 start 拉起默认浏览器', () async {
    final List<String> calls = <String>[];
    final UrlOpener opener = UrlOpener(
      platformOverride: 'windows',
      starter: (String executable, List<String> arguments) async {
        calls.add('$executable ${arguments.join(' ')}');
        return true;
      },
    );

    expect(await opener.open('https://example.com/oauth?x=1'), isTrue);
    expect(calls.single, 'cmd /c start  https://example.com/oauth?x=1');
  });

  test('macOS 与 Linux 使用各自命令', () async {
    for (final (String platform, String command) in <(String, String)>[
      ('macos', 'open'),
      ('linux', 'xdg-open'),
    ]) {
      final List<String> calls = <String>[];
      final UrlOpener opener = UrlOpener(
        platformOverride: platform,
        starter: (String executable, List<String> arguments) async {
          calls.add(executable);
          return true;
        },
      );
      expect(await opener.open('https://example.com'), isTrue);
      expect(calls.single, command);
    }
  });

  test('移动端不支持自动打开', () async {
    final UrlOpener opener = UrlOpener(
      platformOverride: 'android',
      starter: (String executable, List<String> arguments) async => true,
    );

    expect(opener.isSupported, isFalse);
    expect(await opener.open('https://example.com'), isFalse);
  });

  test('拒绝非 http/https 与缺少主机的链接', () async {
    int calls = 0;
    final UrlOpener opener = UrlOpener(
      platformOverride: 'windows',
      starter: (String executable, List<String> arguments) async {
        calls++;
        return true;
      },
    );

    expect(await opener.open('javascript:alert(1)'), isFalse);
    expect(await opener.open('https://'), isFalse);
    expect(await opener.open('not a url'), isFalse);
    expect(calls, 0);
  });

  test('启动进程失败时返回 false', () async {
    final UrlOpener opener = UrlOpener(
      platformOverride: 'linux',
      starter: (String executable, List<String> arguments) async => false,
    );

    expect(await opener.open('https://example.com'), isFalse);
  });
}
