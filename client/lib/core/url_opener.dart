/// 用系统默认浏览器打开链接（桌面端）。
///
/// 只做一件事：把校验过的 http/https 链接交给平台命令。移动端没有通用的
/// 无依赖实现，这里返回 false，由调用方提示用户复制链接；进程启动函数可注入，
/// 便于在测试里断言命令而不真的拉起浏览器。
library;

import 'dart:io';

typedef ProcessStarter = Future<bool> Function(
  String executable,
  List<String> arguments,
);

class UrlOpener {
  UrlOpener({ProcessStarter? starter, String? platformOverride})
      : _starter = starter ?? _defaultStarter,
        _platform = platformOverride ?? Platform.operatingSystem;

  final ProcessStarter _starter;
  final String _platform;

  /// 当前平台是否支持直接拉起浏览器。
  bool get isSupported =>
      _platform == 'windows' || _platform == 'macos' || _platform == 'linux';

  /// 打开链接；返回是否成功交给系统处理。
  Future<bool> open(String url) async {
    final Uri? uri = Uri.tryParse(url);
    if (uri == null ||
        !uri.hasScheme ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty) {
      return false;
    }
    switch (_platform) {
      case 'windows':
        // start 的第一个空参数是窗口标题，避免带引号的 URL 被当成标题。
        return _starter('cmd', <String>['/c', 'start', '', uri.toString()]);
      case 'macos':
        return _starter('open', <String>[uri.toString()]);
      case 'linux':
        return _starter('xdg-open', <String>[uri.toString()]);
      default:
        return false;
    }
  }

  static Future<bool> _defaultStarter(
    String executable,
    List<String> arguments,
  ) async {
    try {
      await Process.start(
        executable,
        arguments,
        mode: ProcessStartMode.detached,
      );
      return true;
    } catch (_) {
      return false;
    }
  }
}
