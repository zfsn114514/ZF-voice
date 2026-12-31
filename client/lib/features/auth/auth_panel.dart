/// 登录 / 注册面板（spec FR-02 / FR-03 / FR-04 / FR-05 / AC-04..08）。
///
/// 内部弹出，不是登录墙：主界面始终可见。无验证码、无邀请码、无手动回调弹窗。
library;

import 'package:material_ui/material_ui.dart';

import '../../design/components/basic.dart';
import '../../design/components/panel.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import 'auth_controller.dart';
import 'social_login.dart';

class AuthPanelView extends StatefulWidget {
  const AuthPanelView({super.key, required this.auth, this.onSocial});

  final AuthController auth;

  /// 社交登录回调；由外壳接入 [SocialLoginFlow]。
  final Future<bool> Function(SocialProvider provider)? onSocial;

  @override
  State<AuthPanelView> createState() => _AuthPanelViewState();
}

class _AuthPanelViewState extends State<AuthPanelView> {
  final TextEditingController _username = TextEditingController();
  final TextEditingController _displayName = TextEditingController();
  final TextEditingController _password = TextEditingController();
  final TextEditingController _confirmPassword = TextEditingController();

  bool _registerMode = false;
  bool _busy = false;

  @override
  void dispose() {
    _username.dispose();
    _displayName.dispose();
    _password.dispose();
    _confirmPassword.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final AuthController auth = widget.auth;
    if (_registerMode) {
      if (_password.text != _confirmPassword.text) {
        ZFToast.show(context, '两次输入的密码不一致', error: true);
        return;
      }
      setState(() => _busy = true);
      await auth.register(
        username: _username.text.trim(),
        displayName: _displayName.text.trim().isEmpty
            ? _username.text.trim()
            : _displayName.text.trim(),
        password: _password.text,
      );
    } else {
      setState(() => _busy = true);
      await auth.login(
        username: _username.text.trim(),
        password: _password.text,
      );
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _guest() async {
    setState(() => _busy = true);
    await widget.auth.guest();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final AuthController auth = widget.auth;
    return ListenableBuilder(
      listenable: auth,
      builder: (BuildContext context, _) {
        final String? error = auth.errorText;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _AuthSegment(
              registerMode: _registerMode,
              onChanged: (bool register) => setState(() => _registerMode = register),
            ),
            const SizedBox(height: ZFSpacing.lg),
            ZFTextField(
              controller: _username,
              label: '用户名',
              hint: '请输入用户名',
              prefixIcon: Icons.person_outline,
            ),
            if (_registerMode) ...[
              const SizedBox(height: ZFSpacing.md),
              ZFTextField(
                controller: _displayName,
                label: '显示名',
                hint: '选填，默认为用户名',
                prefixIcon: Icons.badge_outlined,
              ),
            ],
            const SizedBox(height: ZFSpacing.md),
            ZFTextField(
              controller: _password,
              label: '密码',
              hint: '请输入密码',
              obscure: true,
              prefixIcon: Icons.lock_outline,
            ),
            if (_registerMode) ...[
              const SizedBox(height: ZFSpacing.md),
              ZFTextField(
                controller: _confirmPassword,
                label: '确认密码',
                hint: '再次输入密码',
                obscure: true,
              ),
            ],
            if (error != null) ...[
              const SizedBox(height: ZFSpacing.md),
              Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: ZFSpacing.md, vertical: ZFSpacing.sm),
                decoration: BoxDecoration(
                  color: ZFColors.error.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(ZFRadius.sm + 2),
                  border: Border.all(color: ZFColors.error.withValues(alpha: 0.4)),
                ),
                child: Row(
                  children: <Widget>[
                    const Icon(Icons.error_outline, size: 16, color: ZFColors.error),
                    const SizedBox(width: ZFSpacing.sm),
                    Expanded(
                      child: Text(error,
                          style: const TextStyle(
                              color: ZFColors.error, fontSize: ZFText.bodySm)),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: ZFSpacing.lg),
            ZFButton(
              label: _registerMode ? '注册并进入' : '登录',
              expand: true,
              enabled: !_busy,
              onPressed: _submit,
            ),
            const SizedBox(height: ZFSpacing.md),
            ZFButton(
              label: '游客进入',
              variant: ZFButtonVariant.subtle,
              expand: true,
              enabled: !_busy,
              onPressed: _guest,
            ),
            if (widget.onSocial != null) ...[
              const SizedBox(height: ZFSpacing.md),
              Row(
                children: <Widget>[
                  Expanded(
                    child: ZFButton(
                      label: 'Google',
                      variant: ZFButtonVariant.subtle,
                      onPressed: () => widget.onSocial!(SocialProvider.google),
                    ),
                  ),
                  const SizedBox(width: ZFSpacing.sm),
                  Expanded(
                    child: ZFButton(
                      label: 'GitHub',
                      variant: ZFButtonVariant.subtle,
                      onPressed: () => widget.onSocial!(SocialProvider.github),
                    ),
                  ),
                  const SizedBox(width: ZFSpacing.sm),
                  Expanded(
                    child: ZFButton(
                      label: 'Steam',
                      variant: ZFButtonVariant.subtle,
                      onPressed: () => widget.onSocial!(SocialProvider.steam),
                    ),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}

/// 胶囊分段（登录 / 注册）：滑块式指示，FlClash 的 segmented 观感。
class _AuthSegment extends StatelessWidget {
  const _AuthSegment({required this.registerMode, required this.onChanged});

  final bool registerMode;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color accent = Theme.of(context).colorScheme.primary;
    return Container(
      height: 40,
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: p.overlay,
        borderRadius: BorderRadius.circular(ZFRadius.full),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: <Widget>[
          _tab(context, label: '登录', selected: !registerMode, accent: accent,
              onTap: () => onChanged(false)),
          _tab(context, label: '注册', selected: registerMode, accent: accent,
              onTap: () => onChanged(true)),
        ],
      ),
    );
  }

  Widget _tab(
    BuildContext context, {
    required String label,
    required bool selected,
    required Color accent,
    required VoidCallback onTap,
  }) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: ZFMotion.standard,
          curve: ZFMotion.standardCurve,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? accent.withValues(alpha: 0.18) : Colors.transparent,
            borderRadius: BorderRadius.circular(ZFRadius.full),
            border: Border.all(color: selected ? accent : Colors.transparent),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: ZFText.bodySm,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? p.textPrimary : p.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}
