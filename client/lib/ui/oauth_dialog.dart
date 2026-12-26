/// OAuth 起始与回调对话框：客户端只负责跳转信息与回调交换，不接触第三方密码。
///
/// 由于桌面端无法直接接收 HTTPS 回调，这里采用“复制授权链接 → 浏览器完成授权
/// → 粘贴回调 URL”的流程；回调地址必须与控制平面/第三方平台登记的一致。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/core/runtime_config.dart';
import 'package:zfvoice_client/core/url_opener.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

class OAuthDialog extends StatefulWidget {
  const OAuthDialog({
    super.key,
    required this.client,
    required this.session,
    this.urlOpener,
    this.linkMode = false,
    this.initialProvider = OAuthProvider.github,
  });

  final ControlPlaneClient client;
  final AppSessionController session;

  /// 测试注入的浏览器打开器；生产使用系统默认浏览器。
  final UrlOpener? urlOpener;

  /// true 时把回调得到的 linkToken 直接提交为当前账户的第三方绑定。
  final bool linkMode;
  final OAuthProvider initialProvider;

  static Future<bool?> show(
    BuildContext context, {
    required ControlPlaneClient client,
    required AppSessionController session,
    UrlOpener? urlOpener,
    bool linkMode = false,
    OAuthProvider initialProvider = OAuthProvider.github,
  }) {
    return showDialog<bool>(
      context: context,
      builder: (BuildContext context) => OAuthDialog(
        client: client,
        session: session,
        urlOpener: urlOpener,
        linkMode: linkMode,
        initialProvider: initialProvider,
      ),
    );
  }

  @override
  State<OAuthDialog> createState() => _OAuthDialogState();
}

class _OAuthDialogState extends State<OAuthDialog> {
  final TextEditingController _redirect = TextEditingController(
    text: RuntimeConfig.oauthRedirectUri ?? '',
  );
  final TextEditingController _callbackUrl = TextEditingController();

  late OAuthProvider _provider = widget.initialProvider;
  OAuthStartResult? _start;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _redirect.dispose();
    _callbackUrl.dispose();
    super.dispose();
  }

  Future<void> _startAuthorization() async {
    final String redirect = _redirect.text.trim();
    final Uri? uri = Uri.tryParse(redirect);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      setState(() => _error = '回调地址必须是完整的 https URL');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _start = null;
    });
    final Result<OAuthStartResult> result = await widget.client.oauth.start(
      _provider,
      OAuthStartRequest(redirectUri: redirect),
    );
    if (!mounted) {
      return;
    }
    setState(() {
      _busy = false;
      if (result is ResultSuccess<OAuthStartResult>) {
        _start = result.value;
      } else if (result is ResultFailure<OAuthStartResult>) {
        _error = describeError(result.error);
      }
    });
  }

  Future<void> _copyAuthorizationUrl() async {
    final String? url = _start?.authorizationUrl;
    if (url == null) {
      return;
    }
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('授权链接已复制，请在浏览器中打开')),
    );
  }

  /// 桌面端直接把授权链接交给系统默认浏览器；移动端提示复制。
  Future<void> _openAuthorizationUrl() async {
    final String? url = _start?.authorizationUrl;
    if (url == null) {
      return;
    }
    final UrlOpener opener = widget.urlOpener ?? UrlOpener();
    if (!opener.isSupported) {
      await _copyAuthorizationUrl();
      return;
    }
    final bool opened = await opener.open(url);
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          opened ? '已在系统浏览器打开授权页' : '无法自动打开浏览器，请复制链接手动打开',
        ),
      ),
    );
  }

  Future<void> _completeCallback() async {
    final Uri? uri = Uri.tryParse(_callbackUrl.text.trim());
    final String? code = uri?.queryParameters['code'];
    final String? state = uri?.queryParameters['state'] ?? _start?.state;
    if (code == null || code.isEmpty || state == null || state.isEmpty) {
      setState(() => _error = '回调 URL 中缺少 code 或 state');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    final Result<OAuthCallbackResult> result =
        await widget.client.oauth.callback(
      _provider,
      OAuthCallbackRequest(code: code, state: state),
    );
    if (!mounted) {
      return;
    }
    if (result is ResultFailure<OAuthCallbackResult>) {
      setState(() {
        _busy = false;
        _error = describeError(result.error);
      });
      return;
    }
    final OAuthCallbackResult value =
        (result as ResultSuccess<OAuthCallbackResult>).value;
    if (widget.linkMode) {
      final String? linkToken = value.linkToken;
      if (linkToken == null || linkToken.isEmpty) {
        setState(() {
          _busy = false;
          _error = '未获得关联令牌，请确认已登录当前账户后重试';
        });
        return;
      }
      final Result<User> linkResult = await widget.client.oauth.confirmLink(
        OAuthLinkRequest(linkToken: linkToken),
      );
      if (!mounted) {
        return;
      }
      linkResult.when(
        success: (User _) => Navigator.of(context).pop(true),
        failure: (AppError error) {
          setState(() {
            _busy = false;
            _error = describeError(error);
          });
        },
      );
      return;
    }
    if (value.requiresLinkConfirmation) {
      setState(() {
        _busy = false;
        _error = '该第三方身份已关联其他账户。请先使用密码登录，'
            '再到账户设置中处理第三方身份关联。';
      });
      return;
    }
    widget.session.refreshSession();
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return AlertDialog(
      key: const Key('oauth-dialog'),
      title: Text(widget.linkMode ? '关联第三方账号' : '第三方登录'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                widget.linkMode
                    ? '客户端不会接触第三方密码。请完成授权并粘贴回调 URL，'
                        '客户端会把该第三方身份关联到当前账户。'
                    : '客户端不会接触第三方密码。请复制授权链接到浏览器完成授权，'
                        '再把浏览器地址栏中的完整回调 URL 粘贴回来。',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                      height: 1.4,
                    ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<OAuthProvider>(
                key: const Key('oauth-provider'),
                value: _provider,
                decoration: const InputDecoration(labelText: '提供商'),
                items: const <OAuthProvider>[
                  OAuthProvider.google,
                  OAuthProvider.github,
                  OAuthProvider.steam,
                ]
                    .map(
                      (OAuthProvider provider) =>
                          DropdownMenuItem<OAuthProvider>(
                        value: provider,
                        child: Text(provider.wireValue),
                      ),
                    )
                    .toList(),
                onChanged: _busy
                    ? null
                    : (OAuthProvider? value) {
                        if (value != null) {
                          setState(() => _provider = value);
                        }
                      },
              ),
              const SizedBox(height: 10),
              TextField(
                key: const Key('oauth-redirect'),
                controller: _redirect,
                enabled: !_busy,
                decoration: const InputDecoration(
                  labelText: '回调地址（https）',
                  helperText: '需与控制平面及第三方平台登记的一致',
                ),
              ),
              const SizedBox(height: 10),
              FilledButton.tonal(
                key: const Key('oauth-start'),
                onPressed:
                    _busy ? null : () => unawaited(_startAuthorization()),
                child: const Text('生成授权链接'),
              ),
              if (_start != null) ...<Widget>[
                const SizedBox(height: 10),
                SelectableText(
                  _start!.authorizationUrl,
                  key: const Key('oauth-authorization-url'),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    OutlinedButton.icon(
                      key: const Key('oauth-open-browser'),
                      onPressed: _busy
                          ? null
                          : () => unawaited(_openAuthorizationUrl()),
                      icon: const Icon(Icons.open_in_browser),
                      label: const Text('在浏览器打开'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('oauth-copy-url'),
                      onPressed: _busy
                          ? null
                          : () => unawaited(_copyAuthorizationUrl()),
                      icon: const Icon(Icons.copy),
                      label: const Text('复制授权链接'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const Key('oauth-callback-url'),
                  controller: _callbackUrl,
                  enabled: !_busy,
                  decoration: const InputDecoration(
                    labelText: '粘贴完整回调 URL',
                    hintText: 'https://.../callback?code=...&state=...',
                  ),
                ),
                const SizedBox(height: 10),
                FilledButton(
                  key: const Key('oauth-complete'),
                  onPressed:
                      _busy ? null : () => unawaited(_completeCallback()),
                  child: const Text('完成登录'),
                ),
              ],
              if (_error != null) ...<Widget>[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  key: const Key('oauth-error'),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const Key('oauth-cancel'),
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
      ],
    );
  }
}
