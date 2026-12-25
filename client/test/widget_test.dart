import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/app.dart';

void main() {
  testWidgets('shows the ZFVoice bootstrap placeholder screen',
      (WidgetTester tester) async {
    await tester.pumpWidget(const ZFVoiceApp());

    expect(find.text('ZFVoice'), findsOneWidget);
    expect(find.text('跨平台语音与社区客户端'), findsOneWidget);
    expect(find.text('占位 · 未实现'), findsOneWidget);
    expect(find.textContaining('均未实现'), findsOneWidget);
  });

  testWidgets('unknown routes render an explicit placeholder page',
      (WidgetTester tester) async {
    await tester.pumpWidget(const ZFVoiceApp());
    await tester.pumpAndSettle();

    final NavigatorState navigator =
        tester.state<NavigatorState>(find.byType(Navigator));
    await navigator.pushNamed<void>(
      '${ZFVoiceRoutes.placeholder}/host-status',
    );
    await tester.pumpAndSettle();

    expect(find.text('占位页面'), findsOneWidget);
    expect(find.text('功能未实现：host-status'), findsOneWidget);
    expect(find.text('占位 · 未实现'), findsOneWidget);
  });
}
