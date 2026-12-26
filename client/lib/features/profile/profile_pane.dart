/// 个人 / 设置页：头像与昵称、背景外观参数、版本与更新检查。
///
/// 头像只接受本地选图，不提供 URL 输入框。
library;

import 'dart:async' show unawaited;
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';

import '../../core/app_info.dart';
import '../../design/components/avatar.dart';
import '../../design/components/basic.dart';
import '../../design/components/panel.dart';
import '../../design/theme.dart';
import '../../design/tokens.dart';
import '../../state/appearance_controller.dart';
import '../auth/auth_controller.dart';
import '../auth/auth_models.dart';
import '../update/update_checker.dart';
import 'profile_controller.dart';

class ProfilePane extends StatefulWidget {
  const ProfilePane({
    super.key,
    required this.profile,
    required this.appearance,
    required this.updateChecker,
    required this.auth,
  });

  final ProfileController profile;
  final AppearanceController appearance;
  final UpdateChecker updateChecker;
  final AuthController auth;

  @override
  State<ProfilePane> createState() => _ProfilePaneState();
}

class _ProfilePaneState extends State<ProfilePane> {
  late final TextEditingController _nameCtl =
      TextEditingController(text: widget.profile.user?.displayName ?? '');

  @override
  void dispose() {
    _nameCtl.dispose();
    super.dispose();
  }

  Future<void> _pickAvatar() async {
    try {
      final XFile? file = await openFile(
        acceptedTypeGroups: const <XTypeGroup>[
          XTypeGroup(extensions: <String>['jpg', 'jpeg', 'png', 'webp']),
        ],
      );
      if (file == null) return;
      final Uint8List bytes = await file.readAsBytes();
      final bool ok = await widget.profile.updateAvatar(bytes);
      if (!mounted) return;
      ZFToast.show(
        context,
        ok ? '头像已更新' : (widget.profile.errorText ?? '头像更新失败'),
        error: !ok,
      );
    } on Object catch (_) {
      if (mounted) ZFToast.show(context, '读取图片失败，请重试', error: true);
    }
  }

  Future<void> _saveName() async {
    final bool ok = await widget.profile.updateDisplayName(_nameCtl.text);
    if (!mounted) return;
    ZFToast.show(
      context,
      ok ? '昵称已保存' : (widget.profile.errorText ?? '保存失败'),
      error: !ok,
    );
  }

  Future<void> _pickImageBackground() async {
    final XFile? file = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(extensions: <String>['jpg', 'jpeg', 'png', 'webp', 'gif']),
      ],
    );
    if (file == null) return;
    await widget.appearance.setBackgroundPath(file.path);
  }

  Future<void> _pickVideoBackground() async {
    final XFile? file = await openFile(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(extensions: <String>['mp4', 'webm', 'mov']),
      ],
    );
    if (file == null) return;
    await widget.appearance.setBackgroundVideoPath(file.path);
    if (mounted) {
      ZFToast.show(context, '视频背景已记录；播放需对应平台播放器支持');
    }
  }

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final AuthController auth = widget.auth;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        widget.profile,
        widget.appearance,
        widget.updateChecker,
        auth,
      ]),
      builder: (BuildContext context, _) {
        final AuthUser? user = auth.user;
        return ListView(
          padding: const EdgeInsets.all(ZFSpacing.md),
          children: <Widget>[
            _section(p, '账号', <Widget>[
              Row(
                children: <Widget>[
                  ZFAvatar(
                    bytes: widget.profile.localBytes,
                    name: user?.displayName ?? user?.username ?? '?',
                    radius: 28,
                  ),
                  const SizedBox(width: ZFSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          user?.displayName ?? user?.username ?? '未登录',
                          style: TextStyle(
                              color: p.textPrimary, fontSize: ZFText.bodySm, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: ZFSpacing.xs),
                        Text(
                          user?.role.name ?? '',
                          style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: ZFSpacing.md),
              ZFTextField(controller: _nameCtl, label: '昵称', hint: '1~24 字符，不含 <>'),
              const SizedBox(height: ZFSpacing.sm),
              Row(
                children: <Widget>[
                  Expanded(
                    child: ZFButton(
                      label: widget.profile.busy ? '保存中…' : '保存昵称',
                      onPressed: auth.isAuthenticated ? _saveName : null,
                    ),
                  ),
                  const SizedBox(width: ZFSpacing.sm),
                  Expanded(
                    child: ZFButton(
                      label: '更换头像',
                      variant: ZFButtonVariant.subtle,
                      onPressed: auth.isAuthenticated ? _pickAvatar : null,
                    ),
                  ),
                ],
              ),
            ]),
            _section(p, '背景', <Widget>[
              ZFSlider(
                label: '不透明度',
                value: widget.appearance.backgroundOpacity,
                min: AppearanceSettings.minBackgroundOpacity,
                max: 1,
                onChanged: widget.appearance.setBackgroundOpacity,
              ),
              ZFSlider(
                label: '模糊',
                value: widget.appearance.backgroundBlur,
                min: 0,
                max: AppearanceSettings.maxBackgroundBlur,
                onChanged: widget.appearance.setBackgroundBlur,
              ),
              ZFSlider(
                label: '遮罩强度',
                value: widget.appearance.backgroundMask,
                min: 0,
                max: 1,
                onChanged: widget.appearance.setBackgroundMask,
              ),
              const SizedBox(height: ZFSpacing.sm),
              Row(
                children: <Widget>[
                  Expanded(
                    child: ZFButton(
                      label: '选择图片 / GIF',
                      variant: ZFButtonVariant.subtle,
                      onPressed: _pickImageBackground,
                    ),
                  ),
                  const SizedBox(width: ZFSpacing.sm),
                  Expanded(
                    child: ZFButton(
                      label: '选择视频',
                      variant: ZFButtonVariant.subtle,
                      onPressed: _pickVideoBackground,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: ZFSpacing.sm),
              ZFButton(
                label: '清除背景',
                variant: ZFButtonVariant.subtle,
                onPressed: widget.appearance.clearBackground,
              ),
              if (widget.appearance.backgroundVideoPath != null)
                Padding(
                  padding: const EdgeInsets.only(top: ZFSpacing.sm),
                  child: Text(
                    '视频：${widget.appearance.backgroundVideoPath}',
                    style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption),
                  ),
                ),
            ]),
            _section(p, '关于', <Widget>[
              _RowInfo(label: '版本', value: kAppVersion),
              const SizedBox(height: ZFSpacing.sm),
              ZFButton(
                label: widget.updateChecker.checking ? '检查中…' : '检查更新',
                variant: ZFButtonVariant.subtle,
                onPressed: widget.updateChecker.checking
                    ? null
                    : () => unawaited(widget.updateChecker.check()),
              ),
              if (widget.updateChecker.errorText != null)
                Padding(
                  padding: const EdgeInsets.only(top: ZFSpacing.sm),
                  child: Text(
                    widget.updateChecker.errorText!,
                    style: TextStyle(color: ZFColors.error, fontSize: ZFText.caption),
                  ),
                ),
              if (widget.updateChecker.result != null)
                Padding(
                  padding: const EdgeInsets.only(top: ZFSpacing.sm),
                  child: Text(
                    widget.updateChecker.result!.hasUpdate
                        ? '发现新版本 ${widget.updateChecker.result!.latestVersion}'
                        : '已是最新版本',
                    style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption),
                  ),
                ),
            ]),
          ],
        );
      },
    );
  }

  Widget _section(ZFPalette p, String title, List<Widget> children) => Container(
        margin: const EdgeInsets.only(bottom: ZFSpacing.md),
        padding: const EdgeInsets.all(ZFSpacing.md),
        decoration: BoxDecoration(
          color: p.card,
          borderRadius: BorderRadius.circular(ZFRadius.md),
          border: Border.all(color: p.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(title,
                style: TextStyle(
                    color: p.textPrimary, fontSize: ZFText.bodySm, fontWeight: FontWeight.w600)),
            const SizedBox(height: ZFSpacing.sm),
            ...children,
          ],
        ),
      );
}

class _RowInfo extends StatelessWidget {
  const _RowInfo({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return Row(
      children: <Widget>[
        Text(label, style: TextStyle(color: p.textSecondary, fontSize: ZFText.bodySm)),
        const Spacer(),
        Text(value, style: TextStyle(color: p.textPrimary, fontSize: ZFText.bodySm)),
      ],
    );
  }
}
