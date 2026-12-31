# ZFVoice UI 重做（照搬 FlClash / prism_ui）— 多智能体提示词

> 状态：**已全部完成（S1–S6 已合入 main），本文保留作参考。**

> 用法：每个智能体先贴「A. 通用上下文（每人都要带）」，再贴它负责阶段的那段。
> 阶段之间共享 `design/`、`app/app_shell.dart` 等文件，**并行前先看每段开头的「负责文件」并在各自分支改，最后统一合**；串行做则无需担心。

---

## A. 通用上下文（每个智能体必带）

```
你在 D:\ZF-voice 仓库（GitHub zfsn114514/ZF-voice，main）里工作，任务是把 ZFVoice 本地客户端（Flutter，位于 D:\ZF-voice\client）的 UI 照搬 FlClash 的风格重做。

【参考仓库，只读，GPL-3.0，不要复制进本仓库】
- D:\Ref\FlClash —— concord-net/FlClash 0.9.7 源码（看设计怎么用）：lib/application.dart、lib/manager/theme_manager.dart、lib/views/theme.dart / theme_color.dart / theme_preview.dart、lib/pages/home.dart、lib/ui/scaffold/scaffold.dart、lib/views/dashboard/、lib/common/layout.dart、snapshots/preview-dark.png、preview.png
- D:\Ref\prism_ui —— chen08209/prism_ui 0.2.0（FlClash 的 UI 库），入口 lib/prism_ui.dart；组件 API 以它为准（Surface/Card/ListRow/ListTile/Switch/Slider/SegmentedControl/TonalButton/FilledButton/TextButton/IconButton/TextField/SearchField/AlertDialog/SnapSheet/Sheet/Banner/NullStatus/LiquidGlass/Sidebar/NavigationDock/NavigationBar/ViewScope/PressSurface/OpenContainer/LineChart/ProportionBar…）

【工具链（已升级完成，别重复升级）】
- Flutter 3.50.3 / Dart 3.14.3。SDK 路径 D:\Tools\flutter\bin\flutter.bat（D:\Tools\flutter 是指向 C:\Tools\flutter350\flutter 的目录联接；旧版 3.24.5 备份在 D:\Tools\flutter-3.24.5）。
- 每条 PowerShell 命令开头先恢复 PATH：
  $env:PATH = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')
- 可选加速：$env:PUB_HOSTED_URL='https://pub.flutter-io.cn'; $env:FLUTTER_STORAGE_BASE_URL='https://storage.flutter-io.cn'
- client/pubspec.yaml 已改为 sdk >=3.10.0、flutter >=3.47.0，新增 git 依赖 prism_ui(ref 2c768406144cf0bb04658139f574d0734b82a856) 与官方 material_ui ^1.14.0（Flutter 3.47+ 起 flutter/material.dart 弃用，全仓库 26 个文件已把 `package:flutter/material.dart` 换成 `package:material_ui/material_ui.dart`）。CI .github/workflows/flutter.yml 已改为 3.50.3。
- 当前状态：UI 代码一行未改；`flutter analyze` = 0 issue，`flutter test` 305 例全绿，作为所有阶段的基线，做完必须仍为 0 issue / 全绿。
- 新写 UI 代码优先 `package:flutter/widgets.dart` + `package:prism_ui/prism_ui.dart`（必要时才 `package:material_ui/material_ui.dart`）。注意 prism_ui 与 material_ui 有大量同名符号（Theme/ThemeData/ColorScheme/Colors/ThemeMode/Text/Icon/TextButton/FilledButton/IconButton/TextField/Divider/Checkbox/Slider/Switch…），同时导入时必须 `import 'package:prism_ui/prism_ui.dart' as p;` 或 `hide` 掉冲突名。

【硬约束】
- 只改 UI 呈现层：client/lib/design/**、client/lib/app/**、client/lib/features/** 里各页面的 Widget 文件、client/lib/state/appearance_controller.dart。不要改 core/、features/control_plane/** 以及语音/直播/聊天的网络与媒体管线逻辑（state/、features/voice、features/live 的 controller/api/socket 等）。
- 不降低 docs/LOCAL_CLIENT_SPEC.md 里的 FR/AC；每个阶段结束必须 `flutter analyze` = 0 issue、`flutter test` 全绿（基线 305 例，别删测试来过关）。
- 主题：照搬 FlClash —— 单一种子色 + ColorStyle（vivid / tinted / soft / monochrome）+ LiquidGlassQuality（ultra / standard）。默认深色。原 5 个强调色（blue/cyan/purple/orange/green，见 design/tokens.dart 的 ZFAccent）保留为可选种子色。旧字段名/枚举名尽量保留，减少连带改动。
- prism_ui 有自己的 Theme/ThemeData/ColorScheme/Colors/ThemeMode/Text/Icon/TextButton/FilledButton/IconButton/TextField/Divider/Checkbox/Slider/Switch/Scaffold 等，与 package:flutter/material.dart 同名冲突：同时用到时要 `import 'package:prism_ui/prism_ui.dart' as p;` 或 `hide`。
- 文案保持简体中文；不新增外部图片素材。
- Git：提交信息按改动生成，提交前 `git status` 看只含自己改的文件。GitHub 连接偶发重置，命令统一 `git -c http.proxy= -c https.proxy= ...`，推送失败重试 2~4 次。
- Windows 构建只能走 `D:\ZF-voice\tools\windows-build.ps1 -ApiBaseUrl https://zfvoice-control-plane.zfsn114514.workers.dev`（直接 flutter build windows 会卡死）。Android：需先 `flutter config --android-sdk C:\Android\sdk --jdk-dir D:\Tools\jdk-17`，再 `flutter build apk --debug`（注意 client/android 下可能也要看看 Flutter 3.50 的 Gradle 要求）。
- 完成后回报：改了哪些文件、analyze/test 输出、未解决的坑（如实写，不要报喜不报忧）。
```

---

## B. S1 设计系统（design/）— 负责文件：`client/lib/design/**`

```
你负责 S1 设计系统。目标：把 client/lib/design/ 重写成基于 prism_ui 的 ZFVoice 设计层，让上层页面尽量不改就能变好看。

要做的事：
1) tokens.dart：保留 ZFAccent（5 个种子色）、ZFSpacing、ZFText、ZFMotion；新增 ZFColorStyle（映射 prism_ui 的 ColorStyle 的 4 档）与 ZFGlass（LiquidGlassQuality 档位）；圆角改为连续曲率风格（prism 的 shapes / continuous corner，若 prism 提供 cornerRadius/Shape 工具就用它，否则保留数值但按 FlClash 观感 20~24 卡片、胶囊、圆形图标按钮）。
2) theme.dart：新 ZFPrismTheme（用 prism_ui 的 seededColorScheme(seed, brightness, style) 生成 ColorScheme → prism_ui 的 ThemeData(colorScheme:, fontFamily: 'HarmonyOS Sans SC', fontFamilyFallback: ...)）；同时继续提供旧入口 ZFPaletteExtension（因为全仓库大量代码用 `ZFPaletteExtension.of(context).palette`）——让它从 prism 的 ColorScheme 派生 ZFPalette（background=SurfaceLevel.page、card=容器色、overlay=高容器色、border=outlineVariant、textPrimary=onSurface、textSecondary=onSurfaceVariant、brightness）。旧 ZFTheme.dark/light 保留签名但内部委托新实现，避免一次改爆测试。
3) 组件：把 design/components/ 下 basic.dart（ZFButton/ZFTextField/ZFEmptyState/ZFToggle/ZFBadge… 先读文件看实际符号）、tiles.dart（ZFChannelTile…）、panel.dart、message_bubble.dart、avatar.dart、window_bar.dart 的**渲染层**换成 prism_ui 组件（按原构造参数/语义，别改调用方签名）；message_bubble / background_video / video_background 只换皮不动视频播放逻辑（video_player 播放、遮挡 bug 的修复别弄丢）。
4) design/preview/design_preview_page.dart 更新为新组件展示页（每种组件/色板各一块），供截图验收。
5) 验收：flutter analyze 0 issue；flutter test 全绿；跑 app 的 /design-preview 路由（或 widget 测试 pump）确认不崩。仓库根 docs/UI_REDESIGN_PLAN.md 第 2 节有 FlClash 设计语言拆解，先读再动手。
完成后 git 提交并推送 main，汇报改动清单与遗留问题。
```

---

## C. S2 外壳与导航 — 负责文件：`client/lib/app/**`、`client/lib/design/components/window_bar.dart`

```
你负责 S2 外壳与导航（依赖 S1 的 ZFPrismTheme/ZFPaletteExtension 先落地）。目标：把 app/app_shell.dart（现 731 行，三段列 240|主区|320 + 40px 自绘标题栏 + 窄屏 5 Tab 自写底栏）和 app/zfvoice_app.dart（现 377 行 MaterialApp + Stack[ColoredBox, ZFVideoBackground, AppShell]，builder 里叠 LivePipOverlay，路由含 /design-preview）重写成 FlClash 风格：

- zfvoice_app.dart：用 prism_ui 的 PrismApp 替换 MaterialApp（theme/darkTheme 来自 ZFPrismTheme，themeMode 接 appearance_controller，liquidGlass: LiquidGlassQuality.ultra/standard，标题 title: 'ZFVoice'）；PrismApp 是 WidgetsApp，不含 MaterialLocalizations —— 如果里面还有必须的 Material 组件（如 showDialog/SnackBar/TextField），要么换成 prism 的 AlertDialog/Sheet/Banner/TextField，要么给 PrismApp 传 localizationsDelegates（flutter_localizations 的 GlobalMaterialLocalizations）。视频背景层、LivePipOverlay、路由都要保留可用；外壳透明地叠在背景之上（之前有 AppShell 不透明 Scaffold 遮背景的 bug，别再犯）。
- app_shell.dart：桌面宽屏（≥900）改成 FlClash 结构：左侧 sidebar（图标+标签的导航，用 prism Sidebar / NavigationDestination 或自写 Pill），内容页头（大标题）+ 卡片主区；聊天可保留为右侧 320 列（或按 FlClash 风格做成可拉的侧栏），三块都必须能正常用。窄屏用 prism NavigationBar（或 NavigationDock）底部导航：频道 / 房间 / 聊天 / 直播 / 我的。
- 窗口标题栏：Windows 32 / macOS 28 高度，右侧最小化/最大化/关闭 46px 热区，保留现有拖动/最小化/关闭回调、同步状态 chip（_SyncStatusChip）、登录状态按钮、组件预览入口。
- 功能不能丢：未登录点灰态频道弹登录（AC-03）、频道搜索/创建/重命名/删除 sheet、同步失败横幅+同步状态面板、room.chat.markActiveChannel 调用。
- 测试：test/app/app_shell_test.dart 等可能依赖 MaterialApp/Scaffold；按新结构更新它们（别删覆盖）。
验收：flutter analyze 0 issue、flutter test 全绿；Win 构建后与 FlClash 的 snapshots/preview-dark.png 对照（截图放 docs/ 或回报里描述）。完成后 git 提交并推送 main。
```

---

## D. S3 频道 + 房间 — 负责文件：`client/lib/design/components/tiles.dart`、`client/lib/features/room/**`、`client/lib/features/voice/voice_screen_view.dart`

```
你负责 S3 频道列表 + 房间页面（先读 S1 已落地的 design/ 新组件，直接用 prism_ui 的 Card/ListRow/Surface/Chip/TonalButton/TonalButtonGroup/ProportionBar 等；与 S2 的边界是 app_shell.dart 归 S2，你只改它调用的频道条目组件与房间面板）。目标（见 docs/UI_REDESIGN_PLAN.md 第 3 节对照表）：

- 频道条目 ZFChannelTile：分组卡片/ListRow 观感，在线徽标（绿=在线）、锁（需口令）、直播/语音 chip、选中态高亮；结构签名不变（app_shell.dart 在调）。
- RoomPanel（先读 features/room/room_panel.dart 等）：房间状态大卡（频道名 + 大号在线数 + 说话成员波形/光环/音量条 + 装饰图形）、成员网格（头像/昵称/静音/说话态）、胶囊控制条（麦克风/扬声器/屏幕共享/离开，圆按钮+按压反馈）。
- voice_screen_view.dart（屏幕共享画面）套新皮肤，不碰 voice/ 的 controller、LiveKit、ffi 管线。
- 所有交互/回调/状态读取保持原样（只说 UI 层）；不要改测试断言语义，但可随新 UI 调整查找器。
验收：flutter analyze 0 issue、flutter test 全绿（含 room/voice 相关既有测试）。完成后 git 提交并推送 main，回报截图或视觉描述。
```

---

## E. S4 聊天 — 负责文件：`client/lib/features/chat/chat_view.dart`、`client/lib/design/components/message_bubble.dart`

```
你负责 S4 聊天（依赖 S1 组件；与 S3 的边界是 room/ 与 tiles.dart）。先读 features/chat/chat_view.dart（337 行）与 design/components/message_bubble.dart 与 features/chat 里已有 controller 接口。

- 气泡：自绘气泡+头像+时间线分组（同人连续消息合并、日期分隔），自己/他人/系统消息三种样式，用 prism 颜色与连续圆角、LiquidGlass 可用在输入条。
- 输入条：悬浮胶囊（prism 的 TextField + 圆形发送按钮），附件按钮保留（8 MiB 拦截逻辑在 controller，不动）。
- 附件消息卡片：文件名/大小/下载/取消/预览状态，用 prism Card/ListRow；保持 AttachmentController 的调用不变。
- 未读徽标、滚动到底、`room.chat.markActiveChannel` 等既有行为不变（chat_view 接收 RoomController + AuthController，构造签名别改）。
验收：flutter analyze 0 issue、flutter test 全绿（chat 相关测试很多，别弄挂）。完成后 git 提交并推送 main。
```

---

## F. S5 直播 — 负责文件：`client/lib/features/live/live_view.dart`、`live_pip_overlay.dart`、`client/lib/features/live/**` 的 Widget 文件

```
你负责 S5 直播页面（依赖 S1；不要动 live 的 controller/信令/推流逻辑与直播核心管线，只改 Widget 呈现层：live_view.dart、live_pip_overlay.dart）。

- 直播列表卡片流（封面/占位 + 直播中徽标 + 观众数 + 主播），用 prism Card/ListRow/Chip。
- 开播状态大卡（直播中、时长、观众数 ≤20 软上限、推/拉流状态）+ 胶囊控制条（开播/关播/静音/摄像头/切屏）。
- 观看页顶部悬浮控制层（返回/标题/人数/退出），PiP 浮层沿用 live_pip_controller 的状态机，只换皮肤（保留现有 6 例单测）。
- 系统音频置灰提示（LivePolicy.systemAudioSupported=false）与摄像头降级提示照旧显示。
验收：flutter analyze 0 issue、flutter test 全绿（live 相关单测保留）。完成后 git 提交并推送 main。
```

---

## G. S6 设置 / 我的 / 登录 + 收尾 — 负责文件：`client/lib/features/profile/**`、`client/lib/features/auth/auth_panel.dart`、`client/lib/state/appearance_controller.dart`、`docs/RELEASE_NOTES_2026-12-31.md`

```
你负责 S6 设置/我的/登录 和全部收尾（依赖 S1–S5）。

- ProfilePane：iOS 设置式分组（prism ListRow 分组 + 分组标题/说明），账号信息、头像（本地选图 256 裁方，逻辑不动）、退出登录、外观设置入口、关于（版本/开源许可 GPL-3.0 提示）。
- 主题页（照 FlClash lib/views/theme.dart 的 ThemeView 交互）：ThemeMode 切换、PureBlack/深色、种子色（ZFAccent 5 色 + 可选自定义色）、ColorStyle 4 档（vivid/tinted/soft/monochrome）、LiquidGlass（关 / standard / ultra）、字体、字号；接 appearance_controller 持久化；用 prism 的 SegmentedControl/Switch/ListRow/Slider。
- auth_panel.dart 登录/注册：prism Sheet + 胶囊分段（登录 / 注册 / 社交登录 Google·GitHub·Steam），输入框新样式，保留原有校验、错误提示与回调签名。
- 收尾：全仓库 grep 清掉残留 Material 依赖导致的 analyze issue（0 issue）；flutter test 全绿；跑 tools/windows-build.ps1 重建 Windows 包并烟测启动不崩、视频背景可选；Android：flutter config --android-sdk C:\Android\sdk --jdk-dir D:\Tools\jdk-17 后 flutter build apk --debug（如 Gradle 需要升级按 Flutter 3.50 模板适配）；更新 docs/RELEASE_NOTES_2026-12-31.md 或新写一篇发布说明（Flutter 3.50.3 + prism_ui 依赖、GPL-3.0 说明、UI 重做内容、已知问题）；提交推送 main。
```

---

## H. 可选的并行/分工建议

- 串行（最稳）：S1 → S2 → S3 → S4 → S5 → S6，每条提示词一个智能体。
- 并行：先派一个做 S1；S1 完成后再并行派 S3、S4、S5（各自文件互不重叠）、S6 的 auth_panel 部分；S2 与 S6 的主题页都碰 appearance_controller/外壳，建议 S2 先做完再 S6 主题页，避免冲突。
- 所有智能体都从同一个 main 起点开分支（如 feat/ui-s1-design），完成后合 main 再推送；推送前必跑 analyze + test。
