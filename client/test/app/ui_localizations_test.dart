import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/l10n.dart' show UiLocalizations;
import 'package:zfvoice_client/app/ui_localizations.dart';

void main() {
  test('ZfUiLocalizations.delegate 覆盖 zh / en，其余语言回落英文', () async {
    expect(ZfUiLocalizations.delegate.isSupported(const Locale('zh', 'CN')), isTrue);
    expect(ZfUiLocalizations.delegate.isSupported(const Locale('en', 'US')), isTrue);
    expect(ZfUiLocalizations.delegate.isSupported(const Locale('ja')), isFalse);

    final UiLocalizations zh =
        await ZfUiLocalizations.delegate.load(const Locale('zh', 'CN'));
    expect(zh.showLess, '收起');
    expect(zh.showMore, '展开');
    expect(zh.showPassword, '显示密码');
    expect(zh.hidePassword, '隐藏密码');
    expect(zh.cancel, '取消');
    expect(zh.back, '返回');

    final UiLocalizations en =
        await ZfUiLocalizations.delegate.load(const Locale('ja'));
    expect(en.showLess, 'Collapse');
    expect(en.showPassword, 'Show password');
  });
}
