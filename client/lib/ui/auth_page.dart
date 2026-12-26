/// 登录 / 注册页。OAuth 使用浏览器授权 + 手动回调 URL，不接触第三方密码。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/ui/oauth_dialog.dart';

class AuthPage extends StatefulWidget {
  const AuthPage({super.key, required this.session});

  final AppSessionController session;

  @override
  State<AuthPage> createState() => _AuthPageState();
}

class _AuthPageState extends State<AuthPage> {
  final TextEditingController _username = TextEditingController();
  final TextEditingController _displayName = TextEditingController();
  final TextEditingController _password = TextEditingController();
  final TextEditingController _confirmPassword = TextEditingController();
  final TextEditingController _invitationCode = TextEditingController();

  bool _registerMode = false;
  bool _obscurePassword = true;
  String? _formError;

  @override
  void dispose() {
    _username.dispose();
    _displayName.dispose();
    _password.dispose();
    _confirmPassword.dispose();
    _invitationCode.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final AppSessionController session = widget.session;
    if (_registerMode) {
      if (_password.text != _confirmPassword.text) {
        setState(() => _formError = '两次输入的密码不一致');
        return;
      }
      setState(() => _formError = null);
      await session.register(
        username: _username.text.trim(),
        displayName: _displayName.text.trim(),
        password: _password.text,
        invitationCode: _invitationCode.text.trim(),
      );
      return;
    }
    await session.login(
      username: _username.text.trim(),
      password: _password.text,
    );
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ListenableBuilder(
                listenable: widget.session,
                builder: (BuildContext context, _) {
                  final bool busy = widget.session.busy;
                  final String? error = _formError ?? widget.session.errorText;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Text(
                        _registerMode ? '注册账户' : '登录',
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 16),
                      TextField(
                        key: const Key('auth-username'),
                        controller: _username,
                        enabled: !busy,
                        decoration: const InputDecoration(
                          labelText: '用户名',
                          helperText: '3..32 位字母、数字、下划线或连字符',
                        ),
                      ),
                      if (_registerMode) ...<Widget>[
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('auth-display-name'),
                          controller: _displayName,
                          enabled: !busy,
                          decoration: InputDecoration(
                            labelText: '显示名',
                            helperText:
                                '1..${Contract.maxDisplayNameLength} 个字符',
                          ),
                        ),
                      ],
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('auth-password'),
                        controller: _password,
                        enabled: !busy,
                        obscureText: _obscurePassword,
                        decoration: InputDecoration(
                          labelText: '密码',
                          helperText: _registerMode
                              ? '至少 ${Contract.minPasswordLength} 个字符'
                              : null,
                          suffixIcon: IconButton(
                            key: const Key('auth-password-visibility'),
                            tooltip: _obscurePassword ? '显示密码' : '隐藏密码',
                            onPressed: () => setState(
                              () => _obscurePassword = !_obscurePassword,
                            ),
                            icon: Icon(
                              _obscurePassword
                                  ? Icons.visibility_outlined
                                  : Icons.visibility_off_outlined,
                            ),
                          ),
                        ),
                      ),
                      if (_registerMode) ...<Widget>[
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('auth-password-confirm'),
                          controller: _confirmPassword,
                          enabled: !busy,
                          obscureText: _obscurePassword,
                          decoration: const InputDecoration(
                            labelText: '确认密码',
                          ),
                        ),
                      ],
                      if (_registerMode) ...<Widget>[
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('auth-invitation'),
                          controller: _invitationCode,
                          enabled: !busy,
                          decoration: const InputDecoration(
                            labelText: '邀请码（可选）',
                          ),
                        ),
                      ],
                      const SizedBox(height: 20),
                      if (error != null) ...<Widget>[
                        Text(
                          error,
                          key: const Key('auth-error'),
                          style: Theme.of(context)
                              .textTheme
                              .bodyMedium
                              ?.copyWith(color: colors.error),
                        ),
                        const SizedBox(height: 12),
                      ],
                      FilledButton(
                        key: const Key('auth-submit'),
                        onPressed: busy ? null : () => unawaited(_submit()),
                        child: Text(_registerMode ? '注册并登录' : '登录'),
                      ),
                      const SizedBox(height: 8),
                      TextButton(
                        key: const Key('auth-toggle'),
                        onPressed: busy
                            ? null
                            : () {
                                setState(() {
                                  _registerMode = !_registerMode;
                                  _formError = null;
                                });
                                widget.session.clearError();
                              },
                        child: Text(_registerMode ? '已有账户？去登录' : '没有账户？去注册'),
                      ),
                      const Divider(height: 32),
                      ListTile(
                        key: const Key('oauth-entry'),
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.open_in_browser),
                        title: const Text('第三方登录（OAuth）'),
                        subtitle:
                            const Text('Google / GitHub / Steam，使用浏览器完成授权'),
                        onTap: busy
                            ? null
                            : () => unawaited(
                                  OAuthDialog.show(
                                    context,
                                    client: widget.session.client,
                                    session: widget.session,
                                  ),
                                ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}
