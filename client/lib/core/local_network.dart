/// 本机网络加速：自动发现本机 HTTP 代理并让客户端 HTTP/WebSocket 走它。
///
/// 站点与镜像 Worker 部署在 Cloudflare 边缘，部分网络直连边缘会长时间 TLS 超时；
/// 而本机代理（Clash 等）通常能稳定连通。Dart 的 HttpClient 默认只读进程环境变量，
/// 双击桌面 exe 时拿不到系统代理，因此这里在启动阶段主动探测常见本机代理端口，
/// 用 CONNECT 验证其确实可转发本站域名后才启用，避免误用无关服务。
///
/// 127.0.0.1 / localhost / ::1 始终直连，保证本机 LiveKit 短路不受影响。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 常见本机 HTTP 代理端口（Clash / v2ray / sing-box 默认端口）。
const List<int> kLocalProxyPorts = <int>[7890, 7897, 10809, 1080, 2080, 8888];

String? _discoveredProxy;

/// 在 runApp 之前调用：立即安装 HttpOverrides，随后在后台探测本机代理。
void configureLocalNetwork() {
  HttpOverrides.global = _LocalNetworkOverrides();
  unawaited(_discoverLocalProxy());
}

/// 供诊断/测试读取当前已发现的代理（host:port 形式）。
String? get discoveredLocalProxy => _discoveredProxy;

String _findProxy(Uri uri) {
  final String host = uri.host;
  if (host == '127.0.0.1' || host == 'localhost' || host == '::1') {
    return 'DIRECT';
  }
  final String? proxy = _discoveredProxy;
  if (proxy != null) return 'PROXY $proxy';
  return HttpClient.findProxyFromEnvironment(uri);
}

Future<void> _discoverLocalProxy() async {
  if (!(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) return;
  for (final int port in kLocalProxyPorts) {
    if (_discoveredProxy != null) return;
    if (await _canProxyConnect('127.0.0.1', port)) {
      _discoveredProxy = '127.0.0.1:$port';
      return;
    }
  }
}

/// 向本机端口发一次 HTTP CONNECT，只有返回 200 才认定为可用代理。
Future<bool> _canProxyConnect(String host, int port) async {
  Socket? socket;
  try {
    socket = await Socket.connect(
      host,
      port,
      timeout: const Duration(milliseconds: 300),
    );
    socket.write(
      'CONNECT www.zfsnnb.dpdns.org:443 HTTP/1.1\r\n'
      'Host: www.zfsnnb.dpdns.org:443\r\n\r\n',
    );
    await socket.flush();
    final String banner = await socket
        .map((List<int> bytes) => utf8.decode(bytes))
        .first
        .timeout(const Duration(milliseconds: 600));
    return banner.startsWith('HTTP/1.1 200') ||
        banner.startsWith('HTTP/1.0 200');
  } catch (_) {
    return false;
  } finally {
    socket?.destroy();
  }
}

class _LocalNetworkOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..connectionTimeout = const Duration(seconds: 12)
      ..findProxy = _findProxy;
  }
}
