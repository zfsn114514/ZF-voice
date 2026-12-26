/// 外观设置：持久化、默认值与损坏数据回落。
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/state/appearance_controller.dart';

class _MemoryStore implements AppearanceSettingsStore {
  _MemoryStore([this.value]);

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

void main() {
  test('加载已保存的主题与强调色', () async {
    final _MemoryStore store = _MemoryStore(
      const AppearanceSettings(
        mode: AppAppearanceMode.light,
        accent: AppAppearanceAccent.emerald,
      ),
    );
    final AppearanceController controller = AppearanceController(store: store);
    addTearDown(controller.dispose);

    await controller.load();

    expect(controller.mode, AppAppearanceMode.light);
    expect(controller.accent, AppAppearanceAccent.emerald);
  });

  test('无设置时保持深色与紫罗兰', () async {
    final AppearanceController controller = AppearanceController(
      store: _MemoryStore(),
    );
    addTearDown(controller.dispose);

    await controller.load();

    expect(controller.mode, AppAppearanceMode.dark);
    expect(controller.accent, AppAppearanceAccent.violet);
  });

  test('切换后写入存储，重复设置不重复写', () async {
    final _MemoryStore store = _MemoryStore();
    final AppearanceController controller = AppearanceController(store: store);
    addTearDown(controller.dispose);

    await controller.setMode(AppAppearanceMode.system);
    await controller.setAccent(AppAppearanceAccent.amber);
    await controller.setReduceMotion(true);
    await controller.setAccent(AppAppearanceAccent.amber);

    expect(store.value?.mode, AppAppearanceMode.system);
    expect(store.value?.accent, AppAppearanceAccent.amber);
    expect(store.value?.reduceMotion, isTrue);
    expect(store.saves, 3);
  });

  test('未知字段回落到默认值', () {
    final AppearanceSettings settings = AppearanceSettings.fromJson(
      <String, Object?>{'mode': 'unknown', 'accent': 42},
    );

    expect(settings.mode, AppAppearanceMode.dark);
    expect(settings.accent, AppAppearanceAccent.violet);
  });

  test('加载期间用户已修改时，不被旧快照覆盖', () async {
    final _SlowStore store = _SlowStore();
    final AppearanceController controller = AppearanceController(store: store);
    addTearDown(controller.dispose);

    final Future<void> loading = controller.load();
    await controller.setMode(AppAppearanceMode.light);
    store.complete(
      const AppearanceSettings(
        mode: AppAppearanceMode.system,
        accent: AppAppearanceAccent.rose,
      ),
    );
    await loading;

    expect(controller.mode, AppAppearanceMode.light);
  });

  test('背景路径、不透明度与模糊可持久化并回读', () async {
    final _MemoryStore store = _MemoryStore();
    final AppearanceController controller = AppearanceController(store: store);
    addTearDown(controller.dispose);

    await controller.setBackgroundPath(r'C:\Pictures\bg.gif');
    await controller.setBackgroundOpacity(0.6);
    await controller.setBackgroundBlur(8);

    final AppearanceSettings saved = store.value!;
    expect(saved.backgroundPath, r'C:\Pictures\bg.gif');
    expect(saved.backgroundOpacity, 0.6);
    expect(saved.backgroundBlur, 8);

    final AppearanceSettings restored = AppearanceSettings.fromJson(
      saved.toJson(),
    );
    expect(restored.backgroundPath, r'C:\Pictures\bg.gif');
    expect(restored.backgroundOpacity, 0.6);
    expect(restored.backgroundBlur, 8);
  });

  test('视频背景路径与遮罩强度可持久化并回读', () async {
    final _MemoryStore store = _MemoryStore();
    final AppearanceController controller = AppearanceController(store: store);
    addTearDown(controller.dispose);

    await controller.setBackgroundVideoPath(r'C:\Videos\bg.mp4');
    await controller.setBackgroundMask(0.7);

    final AppearanceSettings saved = store.value!;
    expect(saved.backgroundVideoPath, r'C:\Videos\bg.mp4');
    expect(saved.backgroundMask, 0.7);

    final AppearanceSettings restored = AppearanceSettings.fromJson(
      saved.toJson(),
    );
    expect(restored.backgroundVideoPath, r'C:\Videos\bg.mp4');
    expect(restored.backgroundMask, 0.7);
    expect(restored.hasBackground, isTrue);
  });

  test('遮罩强度越界收敛到 0~1', () async {
    final _MemoryStore store = _MemoryStore();
    final AppearanceController controller = AppearanceController(store: store);
    addTearDown(controller.dispose);

    await controller.setBackgroundMask(3);
    expect(controller.backgroundMask, 1);
    await controller.setBackgroundMask(-1);
    expect(controller.backgroundMask, 0);
  });

  test('清除背景与越界参数收敛到允许区间', () async {
    final _MemoryStore store = _MemoryStore();
    final AppearanceController controller = AppearanceController(store: store);
    addTearDown(controller.dispose);

    await controller.setBackgroundPath(r'C:\Pictures\bg.png');
    await controller.setBackgroundOpacity(5);
    await controller.setBackgroundBlur(-3);
    expect(controller.backgroundOpacity, 1);
    expect(controller.backgroundBlur, 0);

    await controller.setBackgroundPath('   ');
    expect(controller.hasBackground, isFalse);
    expect(store.value?.backgroundPath, isNull);
  });

  test('旧版本设置文件缺少背景字段时回落到默认值', () {
    final AppearanceSettings settings = AppearanceSettings.fromJson(
      <String, Object?>{'version': 1, 'mode': 'light'},
    );

    expect(settings.backgroundPath, isNull);
    expect(settings.hasBackground, isFalse);
    expect(
      settings.backgroundOpacity,
      AppearanceSettings.defaultBackgroundOpacity,
    );
    expect(settings.backgroundBlur, 0);
  });
}

class _SlowStore implements AppearanceSettingsStore {
  final Completer<AppearanceSettings?> _completer =
      Completer<AppearanceSettings?>();

  void complete(AppearanceSettings settings) => _completer.complete(settings);

  @override
  Future<AppearanceSettings?> load() => _completer.future;

  @override
  Future<void> save(AppearanceSettings settings) async {}
}
