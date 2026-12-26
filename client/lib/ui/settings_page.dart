/// 独立设置页：复用语音本地设置，修改后自动写入 `voice_settings.json`。
///
/// 设备枚举与实时切换依赖语音房间内的本地音频轨道，因此不在本页展示；
/// 这里只提供可在进入房间前调整、并对下次加入生效的选项。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
import 'package:zfvoice_client/state/appearance_controller.dart';
import 'package:zfvoice_client/ui/help_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    this.store,
    this.appearance,
    this.backgroundPreviewBuilder,
  });

  /// 测试注入；生产默认写入应用支持目录。
  final VoiceSettingsStore? store;

  /// 应用级外观控制器；为空时不显示外观设置（独立测试可省略）。
  final AppearanceController? appearance;

  /// 自定义背景缩略图构造器；默认读取本地文件，测试可注入避免真实解码。
  final Widget Function(String path)? backgroundPreviewBuilder;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final VoiceSettingsStore _store =
      widget.store ?? FileVoiceSettingsStore();
  VoiceSettings _settings = const VoiceSettings();
  Future<void> _saveQueue = Future<void>.value();
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    widget.appearance?.addListener(_onAppearanceChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.appearance?.removeListener(_onAppearanceChanged);
    super.dispose();
  }

  void _onAppearanceChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _load() async {
    final VoiceSettings? loaded = await _store.load();
    if (!mounted) {
      return;
    }
    setState(() {
      _settings = loaded ?? const VoiceSettings();
      _loading = false;
    });
  }

  void _update(VoiceSettings next) {
    setState(() => _settings = next);
    // 串行写入，避免快速切换时旧快照覆盖新快照。
    _saveQueue = _saveQueue.then((_) => _store.save(next));
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Scaffold(
      key: const Key('settings-page'),
      appBar: AppBar(title: const Text('设置')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : ListView(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                    children: <Widget>[
                      Text(
                        '设置会自动保存，并在下次加入语音房间时生效。',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                      ),
                      const SizedBox(height: 16),
                      if (widget.appearance != null) ...<Widget>[
                        _SettingsCard(
                          title: '外观',
                          children: <Widget>[
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text('主题模式'),
                              subtitle: const Text('跟随系统或强制浅色 / 深色'),
                              trailing: DropdownButton<AppAppearanceMode>(
                                key: const Key('settings-theme-mode'),
                                value: widget.appearance!.mode,
                                underline: const SizedBox.shrink(),
                                onChanged: (AppAppearanceMode? value) {
                                  if (value != null) {
                                    unawaited(
                                      widget.appearance!.setMode(value),
                                    );
                                  }
                                },
                                items: AppAppearanceMode.values
                                    .map(
                                      (AppAppearanceMode mode) =>
                                          DropdownMenuItem<AppAppearanceMode>(
                                        value: mode,
                                        child: Text(mode.label),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              title: const Text('强调色'),
                              subtitle: const Text('用于按钮、选中态与高亮'),
                              trailing: DropdownButton<AppAppearanceAccent>(
                                key: const Key('settings-accent'),
                                value: widget.appearance!.accent,
                                underline: const SizedBox.shrink(),
                                onChanged: (AppAppearanceAccent? value) {
                                  if (value != null) {
                                    unawaited(
                                      widget.appearance!.setAccent(value),
                                    );
                                  }
                                },
                                items: AppAppearanceAccent.values
                                    .map(
                                      (AppAppearanceAccent accent) =>
                                          DropdownMenuItem<AppAppearanceAccent>(
                                        value: accent,
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: <Widget>[
                                            CircleAvatar(
                                              radius: 7,
                                              backgroundColor: accent.color,
                                            ),
                                            const SizedBox(width: 8),
                                            Text(accent.label),
                                          ],
                                        ),
                                      ),
                                    )
                                    .toList(),
                              ),
                            ),
                            SwitchListTile(
                              key: const Key('settings-reduce-motion'),
                              contentPadding: EdgeInsets.zero,
                              title: const Text('减少动画'),
                              subtitle: const Text(
                                '低性能设备或远程桌面场景可关闭过渡动画',
                              ),
                              value: widget.appearance!.reduceMotion,
                              onChanged: (bool value) => unawaited(
                                widget.appearance!.setReduceMotion(value),
                              ),
                            ),
                            const Divider(height: 24),
                            _backgroundTile(context),
                          ],
                        ),
                        const SizedBox(height: 14),
                      ],
                      _SettingsCard(
                        title: '语音房间',
                        children: <Widget>[
                          SwitchListTile(
                            key: const Key('settings-sounds-switch'),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('成员加入/离开提示音'),
                            subtitle: const Text('关闭后不再播放本地提示音'),
                            value: _settings.soundsEnabled,
                            onChanged: (bool value) => _update(
                              _settings.copyWith(soundsEnabled: value),
                            ),
                          ),
                          SwitchListTile(
                            key: const Key('settings-ptt-switch'),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('按住说话（PTT）'),
                            subtitle: const Text(
                              '默认使用 F8；进入语音房间后可在面板重新绑定按键',
                            ),
                            value: _settings.pttEnabled,
                            onChanged: (bool value) => _update(
                              _settings.copyWith(pttEnabled: value),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      _SettingsCard(
                        title: '屏幕共享',
                        children: <Widget>[
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('默认画质'),
                            subtitle: const Text('仅桌面端生效；共享开始后画质会锁定'),
                            trailing: DropdownButton<VoiceScreenShareQuality>(
                              key: const Key('settings-screen-share-quality'),
                              value: _settings.screenShareQuality,
                              underline: const SizedBox.shrink(),
                              onChanged: (VoiceScreenShareQuality? value) {
                                if (value == null) {
                                  return;
                                }
                                _update(
                                  _settings.copyWith(screenShareQuality: value),
                                );
                              },
                              items: VoiceScreenShareQuality.values
                                  .map(
                                    (VoiceScreenShareQuality quality) =>
                                        DropdownMenuItem<
                                            VoiceScreenShareQuality>(
                                      value: quality,
                                      child: Text(quality.label),
                                    ),
                                  )
                                  .toList(),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Card(
                        margin: EdgeInsets.zero,
                        child: ListTile(
                          key: const Key('settings-help'),
                          leading: const Icon(Icons.help_outline),
                          title: const Text('帮助与教程'),
                          subtitle: const Text('查看账户、语音、附件与常见问题'),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (BuildContext context) =>
                                  const HelpPage(),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        '输入/输出设备、降噪与回声消除等选项需要本地音频轨道，'
                        '请在语音房间的音频设置中调整。',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                              height: 1.5,
                            ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }

  Widget _backgroundTile(BuildContext context) {
    final AppearanceController appearance = widget.appearance!;
    final String? path = appearance.backgroundPath;
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        ListTile(
          key: const Key('settings-background'),
          contentPadding: EdgeInsets.zero,
          title: const Text('自定义背景'),
          subtitle: Text(
            path == null ? '选择本机图片或 GIF 作为全站背景，默认关闭' : '当前：$path',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: Wrap(
            spacing: 4,
            children: <Widget>[
              TextButton(
                key: const Key('settings-background-pick'),
                onPressed: () => unawaited(_pickBackground()),
                child: Text(path == null ? '选择' : '更换'),
              ),
              if (path != null)
                TextButton(
                  key: const Key('settings-background-clear'),
                  onPressed: () =>
                      unawaited(appearance.setBackgroundPath(null)),
                  child: const Text('清除'),
                ),
            ],
          ),
        ),
        if (path != null) ...<Widget>[
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              height: 96,
              width: double.infinity,
              child: widget.backgroundPreviewBuilder?.call(path) ??
                  Image.file(
                    File(path),
                    key: const Key('settings-background-preview'),
                    fit: BoxFit.cover,
                    errorBuilder: (
                      BuildContext context,
                      Object error,
                      StackTrace? stack,
                    ) {
                      return ColoredBox(
                        color: colors.surfaceContainerHighest,
                        child: Center(
                          child: Text(
                            '无法读取该文件，请重新选择',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                      );
                    },
                  ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              const SizedBox(
                width: 72,
                child: Text('不透明度'),
              ),
              Expanded(
                child: Slider(
                  key: const Key('settings-background-opacity'),
                  value: appearance.backgroundOpacity,
                  min: AppearanceSettings.minBackgroundOpacity,
                  max: 1,
                  divisions: 19,
                  label: '${(appearance.backgroundOpacity * 100).round()}%',
                  onChanged: (double value) => unawaited(
                    appearance.setBackgroundOpacity(value),
                  ),
                ),
              ),
            ],
          ),
          Row(
            children: <Widget>[
              const SizedBox(
                width: 72,
                child: Text('模糊'),
              ),
              Expanded(
                child: Slider(
                  key: const Key('settings-background-blur'),
                  value: appearance.backgroundBlur,
                  max: AppearanceSettings.maxBackgroundBlur,
                  divisions: 12,
                  label: appearance.backgroundBlur.round().toString(),
                  onChanged: (double value) => unawaited(
                    appearance.setBackgroundBlur(value),
                  ),
                ),
              ),
            ],
          ),
          Text(
            '模糊为 0 即关闭这项 GPU 开销；GIF 背景会保持动图播放。',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
          ),
        ],
      ],
    );
  }

  Future<void> _pickBackground() async {
    final String? path = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => _BackgroundPathDialog(
        initialPath: widget.appearance!.backgroundPath ?? '',
      ),
    );
    if (path == null) {
      return;
    }
    await widget.appearance!.setBackgroundPath(path);
  }
}

/// 输入本机图片绝对路径的选择弹窗。
///
/// 桌面端未引入文件选择插件，先以路径输入 + 存在性校验的方式落地；校验
/// 通过后由调用方写入外观设置。
class _BackgroundPathDialog extends StatefulWidget {
  const _BackgroundPathDialog({required this.initialPath});

  final String initialPath;

  @override
  State<_BackgroundPathDialog> createState() => _BackgroundPathDialogState();
}

class _BackgroundPathDialogState extends State<_BackgroundPathDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initialPath);
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _apply() {
    final String path = _controller.text.trim();
    if (path.isEmpty) {
      setState(() => _error = '请填写图片的绝对路径');
      return;
    }
    if (!File(path).existsSync()) {
      setState(() => _error = '文件不存在：$path');
      return;
    }
    Navigator.of(context).pop(path);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const Key('settings-background-dialog'),
      title: const Text('自定义背景'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text('填写本机图片（PNG / JPEG / WebP）或 GIF 的绝对路径'),
          const SizedBox(height: 12),
          TextField(
            key: const Key('settings-background-path'),
            controller: _controller,
            autofocus: true,
            decoration: InputDecoration(
              hintText: r'例如 C:\Pictures\bg.gif',
              errorText: _error,
            ),
            onSubmitted: (_) => _apply(),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          key: const Key('settings-background-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('settings-background-apply'),
          onPressed: _apply,
          child: const Text('应用'),
        ),
      ],
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: 6),
            ...children,
          ],
        ),
      ),
    );
  }
}
