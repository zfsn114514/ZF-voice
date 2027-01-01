/// 个人 / 设置页：头像与昵称、背景外观参数、版本与更新检查。
///
/// 头像只接受本地选图，不提供 URL 输入框。
library;

import 'dart:async' show unawaited;
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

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
    this.embedded = false,
  });

  final ProfileController profile;
  final AppearanceController appearance;
  final UpdateChecker updateChecker;
  final AuthController auth;

  /// true：嵌入外部滚动容器（如 showZFSheet 的 SingleChildScrollView）时，
  /// 自身列表不再滚动、按内容撑开，避免「ListView 高度无界」布局异常导致弹层空白。
  final bool embedded;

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
      ZFToast.show(context, '视频背景已设置');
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
          shrinkWrap: widget.embedded,
          physics: widget.embedded ? const NeverScrollableScrollPhysics() : null,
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
            _section(p, '外观（FlClash 风格）', <Widget>[
              _label(p, '主题模式'),
              const SizedBox(height: ZFSpacing.xs),
              Wrap(
                spacing: ZFSpacing.sm,
                runSpacing: ZFSpacing.sm,
                children: <Widget>[
                  for (final AppAppearanceMode mode in AppAppearanceMode.values)
                    _Choice(
                      label: mode.label,
                      selected: widget.appearance.mode == mode,
                      onTap: () => widget.appearance.setMode(mode),
                    ),
                ],
              ),
              const SizedBox(height: ZFSpacing.md),
              _label(p, '种子色'),
              const SizedBox(height: ZFSpacing.xs),
              Wrap(
                spacing: ZFSpacing.sm,
                runSpacing: ZFSpacing.sm,
                children: <Widget>[
                  for (final ZFAccent seed in ZFAccent.values)
                    _SeedDot(
                      label: seed.label,
                      color: seed.color,
                      selected: widget.appearance.seed == seed,
                      onTap: () => widget.appearance.setSeed(seed),
                    ),
                ],
              ),
              const SizedBox(height: ZFSpacing.md),
              _label(p, '配色风格'),
              const SizedBox(height: ZFSpacing.xs),
              Wrap(
                spacing: ZFSpacing.sm,
                runSpacing: ZFSpacing.sm,
                children: <Widget>[
                  for (final ZFColorStyle style in ZFColorStyle.values)
                    _Choice(
                      label: style.label,
                      selected: widget.appearance.seed == ZFAccent.monochrome
                          ? style == ZFColorStyle.monochrome
                          : widget.appearance.colorStyle == style,
                      onTap: widget.appearance.seed == ZFAccent.monochrome
                          ? null
                          : () => widget.appearance.setColorStyle(style),
                    ),
                ],
              ),
              const SizedBox(height: ZFSpacing.md),
              _label(p, 'Liquid Glass 毛玻璃'),
              const SizedBox(height: ZFSpacing.xs),
              Wrap(
                spacing: ZFSpacing.sm,
                runSpacing: ZFSpacing.sm,
                children: <Widget>[
                  for (final ZFGlass glass in ZFGlass.values)
                    _Choice(
                      label: glass.label,
                      selected: widget.appearance.glass == glass,
                      onTap: () => widget.appearance.setGlass(glass),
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

  Widget _section(ZFPalette p, String title, List<Widget> children) => Padding(
        padding: const EdgeInsets.only(bottom: ZFSpacing.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(left: ZFSpacing.xs, bottom: ZFSpacing.sm),
              child: Text(
                title,
                style: TextStyle(
                  color: p.textSecondary,
                  fontSize: ZFText.caption,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.4,
                ),
              ),
            ),
            Container(
              padding: const EdgeInsets.all(ZFSpacing.md),
              decoration: BoxDecoration(
                color: p.card,
                borderRadius: BorderRadius.circular(ZFRadius.lg),
                border: Border.all(color: p.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
          ],
        ),
      );
}

Widget _label(ZFPalette p, String text) => Text(
      text,
      style: TextStyle(color: p.textSecondary, fontSize: ZFText.caption),
    );

/// 轻量胶囊选择项（FlClash 风格：选中态用主色描边 + 半透明填充）。
class _Choice extends StatelessWidget {
  const _Choice({required this.label, required this.selected, this.onTap});

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    final Color primary = Theme.of(context).colorScheme.primary;
    return Opacity(
      opacity: onTap == null ? 0.45 : 1,
      child: Material(
        color: selected ? primary.withValues(alpha: 0.16) : p.overlay,
        borderRadius: BorderRadius.circular(ZFRadius.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(ZFRadius.sm),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: ZFSpacing.md,
              vertical: ZFSpacing.xs + 2,
            ),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(ZFRadius.sm),
              border: Border.all(
                color: selected ? primary : p.border,
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: ZFText.bodySm,
                color: selected ? p.textPrimary : p.textSecondary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 种子色圆点项：色点 + 名称。
class _SeedDot extends StatelessWidget {
  const _SeedDot({
    required this.label,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ZFPalette p = ZFPaletteExtension.of(context).palette;
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          AnimatedContainer(
            duration: ZFMotion.standard,
            width: 30,
            height: 30,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? p.textPrimary : Colors.transparent,
                width: 2,
              ),
            ),
            child: selected
                ? const Icon(Icons.check, size: 16, color: Colors.white)
                : null,
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              color: selected ? p.textPrimary : p.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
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
