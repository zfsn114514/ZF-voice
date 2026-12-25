import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/main.dart';

void main() {
  testWidgets('shows the ZFVoice bootstrap screen', (tester) async {
    await tester.pumpWidget(const ZFVoiceApp());

    expect(find.text('ZFVoice'), findsOneWidget);
    expect(find.text('跨平台语音与社区客户端'), findsOneWidget);
  });
}
