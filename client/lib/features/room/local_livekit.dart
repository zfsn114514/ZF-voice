/// 桌面端本机 LiveKit 短路探测。
///
/// 站点下发的 LiveKit 地址通常是公网隧道域名（如 wss://voice.zfsnnb.dpdns.org:443）。
/// 当客户端与 LiveKit 运行在同一台机器上时，走公网再被隧道送回本机既慢又易超时；
/// 而本机 127.0.0.1:7880 直连握手只需几十毫秒。
///
/// 短路前提必须严格校验：把站点签发的 LiveKit 令牌交给本机 `/rtc/validate` 验签；
/// 只有本机返回 200（同一把 API Key 且房间/权限一致）才改写地址。
/// 这样绝不会把别的服务器令牌误发到本机，令牌内容保持原样，
/// 远端经隧道接入的参会者仍与本机参会者处于同一房间、完全互通。
library;

import 'dart:async';
import 'dart:io';

/// 本机 LiveKit 默认信令地址（与 tools/livekit/livekit.yaml 的 port 一致）。
const String kLocalLivekitUrl = 'ws://127.0.0.1:7880';

/// 若本机 LiveKit 认可 [token]，返回本机直连地址；否则原样返回 [url]。
Future<String> preferLocalLivekit(
  String url, {
  String? token,
  Future<bool> Function(String token)? acceptsToken,
}) async {
  if (!(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) return url;
  final Uri? parsed = Uri.tryParse(url);
  if (parsed == null || parsed.host.isEmpty) return url;
  if (_isLoopback(parsed.host)) return url;
  if (token == null || token.isEmpty) return url;
  final bool accepted = acceptsToken != null
      ? await acceptsToken(token)
      : await localLivekitAcceptsToken(token);
  if (!accepted) return url;
  return kLocalLivekitUrl;
}

bool _isLoopback(String host) =>
    host == '127.0.0.1' || host == 'localhost' || host == '::1';

/// 用 LiveKit 访问令牌询问本机 `/rtc/validate`，200 表示同一密钥且权限有效。
Future<bool> localLivekitAcceptsToken(String token) async {
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(milliseconds: 300)
    ..findProxy = (_) => 'DIRECT';
  try {
    final HttpClientRequest request = await client
        .getUrl(Uri.parse('http://127.0.0.1:7880/rtc/validate'))
        .timeout(const Duration(milliseconds: 400));
    request.headers.set('Authorization', 'Bearer $token');
    final HttpClientResponse response = await request.close().timeout(
      const Duration(milliseconds: 400),
    );
    await response.drain<void>();
    return response.statusCode == 200;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}
