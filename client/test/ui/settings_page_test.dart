/// 独立设置页：加载、自动保存与帮助入口。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/url_opener.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/features/update/update_checker.dart';
import 'package:zfvoice_client/features/voice/voice_models.dart';
import 'package:zfvoice_client/features/voice/voice_settings.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/appearance_controller.dart';
import 'package:zfvoice_client/ui/settings_page.dart';

import '../state/controller_test_support.dart';

/// 背景缩略图占位，避免在测试里触发真实图片解码。
Widget _fakePreview(String path) {
  return const SizedBox(
    key: Key('settings-background-preview'),
    child: ColoredBox(color: Colors.black26),
  );
}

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
  Widget Function(String path)? previewBuilder,
  UpdateChecker? updateChecker,
  UrlOpener? urlOpener,
  AppSessionController? session,
}) async {
  tester.view.physicalSize = const Size(900, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData.dark(),
      home: SettingsPage(
        store: store,
        appearance: appearance,
        backgroundPreviewBuilder: previewBuilder,
        updateChecker: updateChecker,
        urlOpener: urlOpener,
        session: session,
      ),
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

  testWidgets('可选择、调节并清除自定义背景', (WidgetTester tester) async {
    // 文件读写放在 runAsync 里，testWidgets 的假异步环境不会推进真实 IO。
    final Directory dir = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('zfvoice-bg'),
    ))!;
    addTearDown(() async {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    });
    final File file = File('${dir.path}${Platform.pathSeparator}bg.png');
    await tester.runAsync(() => file.writeAsBytes(<int>[0x00], flush: true));

    final _MemoryAppearanceStore appearanceStore = _MemoryAppearanceStore();
    final AppearanceController appearance = AppearanceController(
      store: appearanceStore,
    );
    addTearDown(appearance.dispose);

    await _pump(
      tester,
      _MemoryStore(),
      appearance: appearance,
      previewBuilder: _fakePreview,
    );

    await tester.ensureVisible(find.byKey(const Key('settings-background')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-background-pick')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-background-dialog')), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('settings-background-path')),
      file.path,
    );
    await tester.tap(find.byKey(const Key('settings-background-apply')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(appearance.backgroundPath, file.path);
    expect(appearanceStore.value?.backgroundPath, file.path);
    expect(
        find.byKey(const Key('settings-background-preview')), findsOneWidget);

    expect(
      tester.widget<Slider>(find.byKey(const Key('settings-background-blur'))),
      isNotNull,
    );
    await tester.drag(
      find.byKey(const Key('settings-background-blur')),
      const Offset(60, 0),
    );
    await tester.pumpAndSettle();
    expect(appearance.backgroundBlur, greaterThan(0));

    await tester.tap(find.byKey(const Key('settings-background-clear')));
    await tester.pumpAndSettle();
    expect(appearance.hasBackground, isFalse);
    expect(appearanceStore.value?.backgroundPath, isNull);
  });

  testWidgets('背景路径不存在时提示且不写入设置', (WidgetTester tester) async {
    final _MemoryAppearanceStore appearanceStore = _MemoryAppearanceStore();
    final AppearanceController appearance = AppearanceController(
      store: appearanceStore,
    );
    addTearDown(appearance.dispose);

    await _pump(tester, _MemoryStore(), appearance: appearance);
    await tester.ensureVisible(find.byKey(const Key('settings-background')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-background-pick')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const Key('settings-background-path')),
      r'C:\not-exists\bg.png',
    );
    await tester.tap(find.byKey(const Key('settings-background-apply')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('settings-background-dialog')), findsOneWidget);
    expect(find.textContaining('文件不存在'), findsOneWidget);
    expect(appearance.hasBackground, isFalse);
  });

  testWidgets('关于与更新：检查到新版本后可打开下载与发布页', (WidgetTester tester) async {
    final List<String> opened = <String>[];
    final FakeTransport transport = FakeTransport(
      onSend: (ApiHttpRequest request) => ApiHttpResponse(
        statusCode: 200,
        headers: const <String, String>{'content-type': 'application/json'},
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(<String, Object?>{
          'tag_name': 'v0.2.0',
          'html_url': 'https://github.com/zfsn114514/ZF-voice/releases/tag/v0.2.0',
          'body': '新增直播观看',
          'published_at': '2026-12-26T08:00:00Z',
          'assets': <Map<String, Object?>>[
            <String, Object?>{
              'name': 'ZFVoice-0.2.0-windows-x64.zip',
              'browser_download_url':
                  'https://github.com/zfsn114514/ZF-voice/releases/download/v0.2.0/ZFVoice-0.2.0-windows-x64.zip',
              'size': 1024,
              'digest': 'sha256:deadbeef',
            },
          ],
        }))),
      ),
    );
    final UpdateChecker checker = UpdateChecker(
      transport: transport,
      currentVersion: '0.1.0',
      platformHint: 'windows',
    );
    await _pump(
      tester,
      _MemoryStore(),
      updateChecker: checker,
      urlOpener: UrlOpener(
        starter: (String executable, List<String> arguments) async {
          opened.add(arguments.last);
          return true;
        },
        platformOverride: 'windows',
      ),
    );

    await tester.ensureVisible(find.byKey(const Key('settings-update-check')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('settings-update-version')), findsOneWidget);

    await tester.tap(find.byKey(const Key('settings-update-check')));
    await tester.pumpAndSettle();

    expect(find.text('发现新版本 0.2.0'), findsOneWidget);
    expect(find.byKey(const Key('settings-update-asset')), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('settings-update-download')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-update-download')));
    await tester.pumpAndSettle();
    expect(opened.single, contains('ZFVoice-0.2.0-windows-x64.zip'));
  });

  testWidgets('关于与更新：主版本不同时提示不兼容', (WidgetTester tester) async {
    final FakeTransport transport = FakeTransport(
      onSend: (ApiHttpRequest request) => ApiHttpResponse(
        statusCode: 200,
        headers: const <String, String>{'content-type': 'application/json'},
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(<String, Object?>{
          'tag_name': 'v1.0.0',
          'html_url': 'https://github.com/zfsn114514/ZF-voice/releases/tag/v1.0.0',
          'assets': <Object?>[],
        }))),
      ),
    );
    final UpdateChecker checker = UpdateChecker(
      transport: transport,
      currentVersion: '0.1.0',
      platformHint: 'windows',
    );
    await _pump(tester, _MemoryStore(), updateChecker: checker);

    await tester.ensureVisible(find.byKey(const Key('settings-update-check')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('settings-update-check')));
    await tester.pumpAndSettle();

    expect(find.text('发现新版本 1.0.0'), findsOneWidget);
    expect(find.byKey(const Key('settings-update-incompatible')), findsOneWidget);
    expect(find.byKey(const Key('settings-update-download')), findsNothing);
  });

  testWidgets('诊断信息展示版本、API 基址与会话到期并可复制', (WidgetTester tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final AppSessionController session = await loggedInController(
      onSend: (ApiHttpRequest request) => jsonResponse(<String, Object?>{}),
    );
    addTearDown(session.dispose);
    await _pump(tester, _MemoryStore(), session: session);

    expect(
      find.byKey(const Key('settings-diagnostics-version')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<Text>(find.byKey(const Key('settings-diagnostics-api')))
          .data,
      contains('https://'),
    );
    expect(
      tester
          .widget<Text>(find.byKey(const Key('settings-diagnostics-expiry')))
          .data,
      isNot('未登录'),
    );

    await tester.scrollUntilVisible(
      find.byKey(const Key('settings-copy-diagnostics')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.byKey(const Key('settings-copy-diagnostics')));
    await tester.pumpAndSettle();

    expect(copied, contains('ZFVoice'));
    expect(copied, contains('API '));
    expect(find.text('诊断信息已复制'), findsOneWidget);
  });
}
