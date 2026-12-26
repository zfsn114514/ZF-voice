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
