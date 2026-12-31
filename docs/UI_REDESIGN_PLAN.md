# ZFVoice UI 重做方案 — 以 FlClash 为模板

> 状态：**已全部完成（S1–S6 已合入 main）**。最终采用**路线 B**：升级 Flutter 3.50.3 / Dart 3.14，
> 直接依赖 `prism_ui`（FlClash 的 UI 库）+ `material_ui`，本文第 1/4/5 节保留最初方案记录作参考。
> 参考来源：`concord-net/FlClash`（0.9.7，GPL-3.0），已克隆到 `D:\Ref\FlClash`；
> 其 UI 基础库 `chen08209/prism_ui`（0.2.0，GPL-3.0），已克隆到 `D:\Ref\prism_ui`。
> 界面截图：`D:\Ref\FlClash\snapshots\preview-dark.png`、`preview.png`。

## 1. 已确认的事实（决定路线）

| 项 | FlClash 0.9.7 | prism_ui 0.2.0 | 我们 ZFVoice |
| --- | --- | --- | --- |
| 语言/框架 | Flutter | Flutter | Flutter **3.24.5 / Dart 3.5.4** |
| 版本要求 | Dart ≥ 3.10，Flutter ≥ 3.50 | Dart ≥ 3.10，Flutter ≥ 3.47 | 未达标 |
| 许可证 | GPL-3.0 | GPL-3.0 | — |

**初始结论（路线 A，已被最终决策取代）：FlClash 的 UI 包（prism_ui）在当前 Flutter 3.24.5 上不能直接依赖**
（版本语法不兼容 + GPL-3.0 会传染整个仓库）；当时建议拿它的设计语言当规格自写组件。

**最终决策（2026-12-31，路线 B）**：用户确认照搬 FlClash 的 UI 库并接受 GPL-3.0，工具链升级到
Flutter 3.50.3 / Dart 3.14.3，直接依赖 `prism_ui`（git ref `2c76840`）+ 官方 `material_ui`，
主题与外壳走 `ZFTheme.prismTheme / materialFromPrism` 与 `PrismApp`；S1–S6 已按此路线全部完成并合入 main。

## 2. 从 FlClash 拆出来的设计语言（要复刻的点）

- **颜色**：不是死色板，而是「选一个种子色 → 生成整套明/暗色 + 4 种风格（ColorStyle）」；
  深色是暖调近黑，不靠纯黑；状态用高饱和语义色（绿=运行、橙=活动、红=危险），大数字高对比。
- **形状**：连续曲率圆角（superellipse 观感，不是死板圆弧）；卡片 20~24 圆角、胶囊按钮、
  圆形图标按钮、内嵌分组（iOS 设置式）列表。
- **排版**：标题粗、大数字大；说明文字小且低对比；粗体标题 + 细体说明的层级分明；
  内置字体（我们继续用 HarmonyOS Sans SC + JetBrains Mono）。
- **桌面布局**：左侧窄图标+标签导航栏 → 顶部页标题 → 响应式卡片网格（不是现在的三段纯列）；
  移动端：底部导航 + 分组卡片列表 + 悬浮圆按钮。
- **招牌组件**：状态大卡（徽标 + 大数字 + 波形图/进度条 + 装饰图形）、SegmentedControl
  胶囊分段、iOS 开关、ListRow 设置行、可吸附高度的 Sheet、Banner、液态玻璃/Liquid Glass 质感、
  主题切换淡入淡出、按压回弹。
- **动效**：页面与主题交叉淡入、Tab 淡入切换、Sheet 多档吸附、按压弹起。

## 3. ZFVoice 现状 → 目标形态对照

| 模块 | 现在 | 目标（FlClash 风） |
| --- | --- | --- |
| design 层 | `tokens.dart`(156 行)/`theme.dart`(104 行) + 7 个组件文件，扁平色板 + Material 3 ThemeData | **重写**：种子色生成明暗双色板（4 风格）、连续圆角/阴影/间距/字阶令牌、自写组件库 |
| 外壳 `app/app_shell.dart`(781 行) | 三段固定列：240 频道栏｜主区｜320 聊天；40px 自绘标题栏 | 左侧导航栏（图标+标签，可收起）+ 内容页（标题 + 卡片网格）；窄屏底部导航；窗口标题栏对齐 FlClash 32px 风格 |
| 频道列表 | 普通 ListTile 风格 | 分组卡片 / ListRow 风格；在线徽标、直播/锁/语音状态 chip |
| 房间面板 | 列表+按钮 | 状态大卡（频道名 + 大号在线数 + 说话成员波形/光环）+ 胶囊控制条（麦克风/扬声器/屏幕共享/离开）+ 成员网格 |
| 聊天 | 自绘气泡 | 气泡+头像+分组时间线；底部输入条做成悬浮胶囊；附件卡片 |
| 直播 | 列表/开播/观看页 | 直播卡片流（封面 + 直播中徽标）+ 开播状态大卡 + 观看页顶部悬浮控制、PiP 沿用 |
| 我的 / 设置 | ProfilePane | iOS 设置式分组（ListRow + Segmented + Switch + Slider） |
| 登录 / 注册 | 底部 Sheet 表单 | 同款 Sheet + 胶囊分段（登录/注册）+ 输入框新样式 |
| 设计预览页 `design_preview_page.dart` | 现有组件罗列 | 更新为新组件库展示页，每阶段截图验收用 |
| 视频背景 | 已修好并可播放 | 保留（放在新外壳的透明内容层之下，不冲突） |

**不动的部分**：`core/`、`state/`、`features/*` 的业务逻辑与网络/语音/直播管线；只改
`design/`、`app/` 外壳和 `features/` 里页面的呈现层（Widget 部分）。`LOCAL_CLIENT_SPEC.md`
的 FR/AC 不降低。

## 4. 实施阶段（每期独立可验收、独立提交推送）

> 注：下表阶段已按**路线 B（升级 Flutter 3.50.3 + 直接依赖 prism_ui）**全部落地，S1–S6 提交见
> `docs/RELEASE_NOTES_2026-12-31.md` 第六节。

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| S1 设计系统 | 重写 `design/tokens.dart`、`theme.dart`：单种子色 → 明/暗 4 风格色板（复刻 HCT/ColorStyle 思路的关键色，不搬源码）；圆角/阴影/间距/字阶；基础组件：Surface/Card、Button（主要/幽灵/危险/次色、胶囊）、IconButton、TextField、Switch、Slider、Badge/Chip、SegmentedControl、ListRow、Sheet、Toast | `flutter analyze` 0；`flutter test` 全绿；设计预览页截图 |
| S2 外壳与导航 | 桌面侧栏 + 内容页头 + 响应式（窄屏底部导航）；32px 窗口栏；主题色/外观设置接入 | 截图对照 FlClash dashboard |
| S3 频道 + 房间 | 频道卡片列表、房间状态大卡、胶囊控制条、成员网格、屏幕共享状态 | 截图；真机进房烟测 |
| S4 聊天 | 消息列表、悬浮输入条、附件卡片、未读徽标 | 截图；既有聊天测试全绿 |
| S5 直播 | 直播列表卡、开播卡、观看页控制层、PiP 新皮肤 | 截图；直播相关单测全绿 |
| S6 设置 / 我的 / 登录 + 收尾 | iOS 设置式分组、主题页（色彩/玻璃/字阶）、登录 Sheet、全量回归 | analyze/test 全绿；Windows 包重建 + 截图；Android debug APK 重建 |

预计改动集中在 `client/lib/design/`（约 1.5k→3~4k 行，纯 Dart 自写）、`app/app_shell.dart`、
`app/zfvoice_app.dart` 及 `features/*` 的页面 Widget 文件；新增 1 个主题设置（种子色/风格），
默认仍深色、仍保留 5 个强调色入口与视频背景。

## 5. 需要你拍板的三件事

1. **路线**：A) 留在 Flutter 3.24.5，自写 FlClash 风格组件（推荐，零升级风险）；
   B) 升 Flutter 到 3.50+ 并直接依赖 prism_ui（不推荐：全套插件与构建链迁移，Windows/Android 都要重验）。
2. **主题取舍**：照搬 FlClash 的「单种子色 + 4 风格 + Liquid Glass」？还是保留现有 5 个
   强调色切换、只把视觉换成 FlClash 风？（建议：两者合并——保留 5 个强调色作为种子，
   增加风格/玻璃开关，视频背景保留。）
3. **范围**：全部页面一次做完（S1–S6），还是先做 S1–S2 看效果再继续？
