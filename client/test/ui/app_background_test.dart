/// 根背景层：无背景时不影响布局，文件缺失时回落到底色。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/ui/widgets/app_background.dart';

Widget _fakeImage(
  BuildContext context,
  String path,
  BoxFit fit,
  Widget Function(BuildContext, Object, StackTrace?)? onError,
) {
  return const ColoredBox(color: Colors.black12);
}

void main() {
  late Directory dir;
  late File file;

  // 文件系统读写放在 setUp，避免在 testWidgets 的假异步环境里等待真实 IO。
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('zfvoice-bg');
    file = File('${dir.path}${Platform.pathSeparator}bg.png');
    await file.writeAsBytes(<int>[0x00], flush: true);
  });

  tearDown(() async {
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });

  testWidgets('未配置背景时只渲染子节点', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: AppBackground(
          path: null,
          child: Text('内容'),
        ),
      ),
    );

    expect(find.text('内容'), findsOneWidget);
    expect(find.byKey(AppBackground.imageKey), findsNothing);
  });

  testWidgets('配置背景时渲染图片层且不拦截手势', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: AppBackground(
          path: file.path,
          opacity: 0.5,
          blur: 4,
          imageBuilder: _fakeImage,
          child: const Text('内容'),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(AppBackground.imageKey), findsOneWidget);
    expect(find.text('内容'), findsOneWidget);
    final Opacity opacity = tester.widget<Opacity>(
      find.ancestor(
        of: find.byKey(AppBackground.imageKey),
        matching: find.byType(Opacity),
      ),
    );
    expect(opacity.opacity, 0.5);
    expect(
      tester
          .widgetList<IgnorePointer>(
            find.ancestor(
              of: find.byKey(AppBackground.imageKey),
              matching: find.byType(IgnorePointer),
            ),
          )
          .any((IgnorePointer guard) => guard.ignoring),
      isTrue,
    );
    expect(
      find.ancestor(
        of: find.byKey(AppBackground.imageKey),
        matching: find.byType(ImageFiltered),
      ),
      findsOneWidget,
    );
  });

  testWidgets('文件缺失时回落到底色不抛异常', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: AppBackground(
          path: r'C:\not-exists\bg.png',
          child: Text('内容'),
        ),
      ),
    );
    await tester.pump();

    expect(find.byKey(AppBackground.fallbackKey), findsOneWidget);
    expect(find.text('内容'), findsOneWidget);
  });
}
