/// 运行时配置：仅通过编译期 `--dart-define` 注入，不在源码中硬编码任何
/// 服务器地址、密钥或凭据。
///
/// 用法：
/// ```
/// flutter run --dart-define=ZFVOICE_API_BASE_URL=https://example.invalid
/// ```
/// 未注入时应用显示配置引导页，不会自动连接任何地址。
library;

abstract final class RuntimeConfig {
  /// 控制平面基址的编译期注入键。
  static const String baseUrlDefineName = 'ZFVOICE_API_BASE_URL';

  static const String _rawBaseUrl = String.fromEnvironment(baseUrlDefineName);

  /// 编译期注入的控制平面基址；未注入或为空白时返回 null。
  static String? get injectedBaseUrl {
    final String trimmed = _rawBaseUrl.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// 本地开发可用的基址格式提示（仅文案，不用于自动连接）。
  static const String baseUrlHint = 'https://<你的控制平面域名> 或 http://127.0.0.1:<端口>';
}
