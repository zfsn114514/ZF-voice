/// 独立设置页：复用语音本地设置，修改后自动写入 `voice_settings.json`。
///
/// 设备枚举与实时切换依赖语音房间内的本地音频轨道，因此不在本页展示；
/// 这里只提供可在进入房间前调整、并对下次加入生效的选项。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
import 'package:zfvoice_client/ui/help_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, this.store});

  /// 测试注入；生产默认写入应用支持目录。
  final VoiceSettingsStore? store;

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
    unawaited(_load());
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
