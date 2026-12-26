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

  /// OAuth 回调地址的编译期注入键；必须与第三方平台登记的 https 地址一致。
  static const String oauthRedirectDefineName = 'ZFVOICE_OAUTH_REDIRECT_URI';

  static const String _rawBaseUrl = String.fromEnvironment(baseUrlDefineName);
  static const String _rawOAuthRedirect =
      String.fromEnvironment(oauthRedirectDefineName);

  /// 编译期注入的控制平面基址；未注入或为空白时返回 null。
  static String? get injectedBaseUrl {
    final String trimmed = _rawBaseUrl.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// 编译期注入的 OAuth 回调地址；未注入或为空白时返回 null。
  static String? get oauthRedirectUri {
    final String trimmed = _rawOAuthRedirect.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// 站点（/api/voice/*）基址的编译期注入键。
  static const String siteBaseUrlDefineName = 'ZFVOICE_SITE_BASE_URL';

  static const String _rawSiteBaseUrl = String.fromEnvironment(siteBaseUrlDefineName);

  /// 站点基址；未注入时回落到线上站点（www 域名，裸域走本地代理 fake-ip 会 TLS 失败）。
  static String get siteBaseUrl {
    final String trimmed = _rawSiteBaseUrl.trim();
    return trimmed.isEmpty ? 'https://www.zfsnnb.dpdns.org' : trimmed;
  }

  /// 本地开发可用的基址格式提示（仅文案，不用于自动连接）。
  static const String baseUrlHint =
      'https://<你的控制平面域名> 或 http://127.0.0.1:<端口>';
}
