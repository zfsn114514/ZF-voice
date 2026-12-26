/// 独立设置页：加载、自动保存与帮助入口。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
import 'package:zfvoice_client/state/appearance_controller.dart';
import 'package:zfvoice_client/ui/settings_page.dart';

class _MemoryStore implements VoiceSettingsStore {
  _MemoryStore([this.value]);

  VoiceSettings? value;
  int saves = 0;

  @override
  Future<VoiceSettings?> load() async => value;

  @override
  Future<void> save(VoiceSettings settings) async {
    value = settings;
    saves++;
  }
}

class _MemoryAppearanceStore implements AppearanceSettingsStore {
  _MemoryAppearanceStore([this.value]);

  AppearanceSettings? value;
  int saves = 0;

  @override
  Future<AppearanceSettings?> load() async => value;

  @override
  Future<void> save(AppearanceSettings settings) async {
    value = settings;
    saves++;
  }
}

Future<void> _pump(
  WidgetTester tester,
  VoiceSettingsStore store, {
  AppearanceController? appearance,
}) async {
  tester.view.physicalSize = const Size(900, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: SettingsPage(store: store, appearance: appearance),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('加载已有设置，切换开关与画质后自动保存', (WidgetTester tester) async {
    final _MemoryStore store = _MemoryStore(
      const VoiceSettings(
        soundsEnabled: false,
        pttEnabled: true,
        screenShareQuality: VoiceScreenShareQuality.p720,
      ),
    );
    await _pump(tester, store);

    expect(find.byKey(const Key('settings-page')), findsOneWidget);
    expect(
      tester
          .widget<SwitchListTile>(
            find.byKey(const Key('settings-sounds-switch')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<SwitchListTile>(
            find.byKey(const Key('settings-ptt-switch')),
          )
          .value,
      isTrue,
    );

    await tester.tap(find.byKey(const Key('settings-sounds-switch')));
    await tester.pumpAndSettle();
    expect(store.value?.soundsEnabled, isTrue);

    await tester.tap(find.byKey(const Key('settings-ptt-switch')));
    await tester.pumpAndSettle();
    expect(store.value?.pttEnabled, isFalse);

    await tester.tap(find.byKey(const Key('settings-screen-share-quality')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('4K').last);
    await tester.pumpAndSettle();

    expect(store.value?.screenShareQuality, VoiceScreenShareQuality.p2160);
    expect(store.saves, greaterThanOrEqualTo(3));
  });

  testWidgets('可切换主题模式与强调色并写入外观存储', (WidgetTester tester) async {
    final _MemoryStore voiceStore = _MemoryStore();
    final _MemoryAppearanceStore appearanceStore = _MemoryAppearanceStore(
      const AppearanceSettings(
        mode: AppAppearanceMode.light,
        accent: AppAppearanceAccent.cyan,
      ),
    );
    final AppearanceController appearance = AppearanceController(
      store: appearanceStore,
    );
    await appearance.load();
    addTearDown(appearance.dispose);

    await _pump(tester, voiceStore, appearance: appearance);

    expect(
      tester
          .widget<DropdownButton<AppAppearanceMode>>(
            find.byKey(const Key('settings-theme-mode')),
          )
          .value,
      AppAppearanceMode.light,
    );
    expect(
      tester
          .widget<DropdownButton<AppAppearanceAccent>>(
            find.byKey(const Key('settings-accent')),
          )
          .value,
      AppAppearanceAccent.cyan,
    );

    await tester.tap(find.byKey(const Key('settings-theme-mode')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('深色').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('settings-accent')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('玫瑰').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('settings-reduce-motion')));
    await tester.pumpAndSettle();

    expect(appearance.mode, AppAppearanceMode.dark);
    expect(appearance.accent, AppAppearanceAccent.rose);
    expect(appearance.reduceMotion, isTrue);
    expect(appearanceStore.value?.mode, AppAppearanceMode.dark);
    expect(appearanceStore.value?.accent, AppAppearanceAccent.rose);
    expect(appearanceStore.value?.reduceMotion, isTrue);
    expect(appearanceStore.saves, greaterThanOrEqualTo(3));
  });

  testWidgets('无设置时使用默认值，并可打开帮助页', (WidgetTester tester) async {
    final _MemoryStore store = _MemoryStore();
    await _pump(tester, store);

    expect(
      tester
          .widget<SwitchListTile>(
            find.byKey(const Key('settings-sounds-switch')),
          )
          .value,
      isTrue,
    );
    expect(
      tester
          .widget<SwitchListTile>(
            find.byKey(const Key('settings-ptt-switch')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<DropdownButton<VoiceScreenShareQuality>>(
            find.byKey(const Key('settings-screen-share-quality')),
          )
          .value,
      VoiceScreenShareQuality.p1080,
    );

    await tester.tap(find.byKey(const Key('settings-help')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('help-page')), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-page')), findsOneWidget);
  });
}
