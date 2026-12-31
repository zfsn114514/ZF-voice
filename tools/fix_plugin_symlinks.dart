// 修复 Windows 插件符号链接（flutter pub get 在本机创建链接时会误报 errno 6「句柄无效」，
// 但链接实际已经建好）。本脚本读取 .flutter-plugins-dependencies，逐个创建缺失的链接，
// 并以链接目标里的 pubspec.yaml 是否存在作为成功判据，不依赖 createSync 是否抛异常。
//
// 用法（在仓库根目录）：dart run tools/fix_plugin_symlinks.dart [clientDir]
import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  final clientDir = args.isNotEmpty ? args.first : 'client';
  final depsFile = File('$clientDir/.flutter-plugins-dependencies');
  if (!depsFile.existsSync()) {
    stderr.writeln('找不到 ${depsFile.path}，先运行 flutter pub get');
    exitCode = 1;
    return;
  }
  final deps = jsonDecode(depsFile.readAsStringSync()) as Map<String, dynamic>;
  final plugins = (deps['plugins']?['windows'] as List?) ?? const [];
  final linkDir = Directory('$clientDir/windows/flutter/ephemeral/.plugin_symlinks');
  linkDir.createSync(recursive: true);

  var created = 0;
  var failed = 0;
  for (final item in plugins) {
    final name = (item as Map)['name'] as String;
    final target = item['path'] as String;
    final dest = '${linkDir.path}${Platform.pathSeparator}$name';
    if (File('$dest${Platform.pathSeparator}pubspec.yaml').existsSync()) {
      continue;
    }
    // 清掉失效/指向旧位置的旧条目。
    if (Link(dest).existsSync() || FileSystemEntity.isDirectorySync(dest)) {
      try {
        Link(dest).deleteSync();
      } catch (_) {
        Directory(dest).deleteSync(recursive: true);
      }
    }
    try {
      Link(dest).createSync(target);
    } on FileSystemException catch (e) {
      // 本机常见：链接已创建但误报 errno 6，用最终判据确认。
      if (!File('$dest${Platform.pathSeparator}pubspec.yaml').existsSync()) {
        stderr.writeln('  ✗ $name: ${e.message} (${e.osError?.errorCode})');
        failed++;
        continue;
      }
    }
    if (File('$dest${Platform.pathSeparator}pubspec.yaml').existsSync()) {
      created++;
    } else {
      stderr.writeln('  ✗ $name: 链接创建后仍不可用');
      failed++;
    }
  }
  stdout.writeln('  → 插件符号链接：新建 $created 个，失败 $failed 个（共 ${plugins.length} 个 Windows 插件）');
  if (failed > 0) exitCode = 1;
}
