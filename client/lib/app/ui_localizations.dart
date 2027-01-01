/// prism_ui 组件内置文案（`UiLocalizations`）的中文 / 英文实现。
///
/// prism_ui 的 NavigationSidebar、输入框、弹层等组件在 build 时通过
/// `UiLocalizations.of(context)` 读取「收起 / 展开 / 显示密码」等少量文案。
/// 如果 PrismApp 没有注册对应的 LocalizationsDelegate：
/// - debug 下触发断言「No UiLocalizations found」；
/// - release 下 assert 被剔除，`localizations!` 空值抛错，整块子树退化成
///   灰色 ErrorWidget（真实桌面窗口 ≥900 宽时侧栏一出错，整个主界面空白）。
///
/// 文案对齐 FlClash 的简体中文翻译；其余语言回落英文。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:prism_ui/prism_ui.dart' show UiLocalizations;

class ZfUiLocalizations implements UiLocalizations {
  const ZfUiLocalizations(this.locale);

  final Locale locale;

  static const LocalizationsDelegate<UiLocalizations> delegate =
      _ZfUiLocalizationsDelegate();

  bool get _zh => locale.languageCode == 'zh';

  @override
  String get back => _zh ? '返回' : 'Back';

  @override
  String get cancel => _zh ? '取消' : 'Cancel';

  @override
  String get clearSearch => _zh ? '清除搜索' : 'Clear search';

  @override
  String get close => _zh ? '关闭' : 'Close';

  @override
  String get copy => _zh ? '复制' : 'Copy';

  @override
  String get cut => _zh ? '剪切' : 'Cut';

  @override
  String get dialog => _zh ? '对话框' : 'Dialog';

  @override
  String get hidePassword => _zh ? '隐藏密码' : 'Hide password';

  @override
  String get more => _zh ? '更多' : 'More';

  @override
  String get noSearchResults => _zh ? '没有匹配的结果' : 'No matching results';

  @override
  String get paste => _zh ? '粘贴' : 'Paste';

  @override
  String get reset => _zh ? '重置' : 'Reset';

  @override
  String get search => _zh ? '搜索' : 'Search';

  @override
  String get select => _zh ? '选中' : 'Select';

  @override
  String get selectAll => _zh ? '全选' : 'Select all';

  @override
  String get showLess => _zh ? '收起' : 'Collapse';

  @override
  String get showMore => _zh ? '展开' : 'Expand';

  @override
  String get showPassword => _zh ? '显示密码' : 'Show password';

  @override
  String get sort => _zh ? '排序' : 'Sort';

  @override
  String get submit => _zh ? '提交' : 'Submit';
}

class _ZfUiLocalizationsDelegate extends LocalizationsDelegate<UiLocalizations> {
  const _ZfUiLocalizationsDelegate();

  @override
  bool isSupported(Locale locale) =>
      locale.languageCode == 'zh' || locale.languageCode == 'en';

  @override
  Future<UiLocalizations> load(Locale locale) =>
      SynchronousFuture<UiLocalizations>(ZfUiLocalizations(locale));

  @override
  bool shouldReload(_ZfUiLocalizationsDelegate old) => false;
}
