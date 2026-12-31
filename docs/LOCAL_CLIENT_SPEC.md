# ZFVoice 本地客户端 · 需求规格 v1

- 状态：**待用户确认（未开工）**。用户明确「我说开干再开干」。
- 覆盖范围：全量需求（含**已完成能力基线**，见附录 A；与新定位的冲突及清理清单见附录 B）。
- 日期：2026-12-26
- 依据：本轮需求对齐结论 + 站点源码实测（`D:\ZFSNwebsite\voice`、`D:\ZFSNwebsite\src\voice-*.js`、`schema\*.sql`）
- 生成方式：spec-writer（Spec / Plan / Task Breakdown / Assumptions）

---

## 0. 定位（一句话）

ZF 语音（`https://zfsnnb.dpdns.org/voice`）的 **Windows / Android 本地客户端**：账号、频道、成员、聊天、文件、头像与网站双向同步，媒体走网站那台自托管 LiveKit。**不产出任何 Web / H5 端**。

---

# 1. Spec（功能性，技术无关）

## 1.1 目的

让用户不必开浏览器就能进入自己的语音站点：一次登录长期有效、启动即见内容、房间能力与网页完全对齐，并提供网页没有的直播开播/观看。

## 1.2 用户与场景

| 角色 | 场景 |
|---|---|
| 站点用户 | 开机打开软件 → 直接看到频道列表 → 双击进房 → 说话、听、聊天、看共享 |
| 新用户 | 在软件内注册（无验证码、无邀请码）→ 设置头像 → 进房 |
| 临时访客 | 一键游客身份 → 进房说话 → 关闭后失效 |
| 主播 | 在房间内一键开播摄像头或屏幕 → 网页端和其他客户端都能看 |
| 管理员 | 在房间内对成员踢出/禁言（沿用站点权限） |

## 1.3 功能需求

### FR-01 免登录墙启动
1. 启动后直接进入主界面，不出现阻塞式登录页。
2. 已登录：自动恢复会话，直接显示频道列表与自己的资料。
3. 未登录：显示上次缓存的频道列表（灰态）+ 顶部「登录」入口；点击灰态频道时提示登录。

### FR-02 账号登录
1. 账号 + 密码登录，**不做图形验证码、不做邀请码、不做 Turnstile**。
2. 提供「记住我」开关，默认开启；开启后不再要求输入密码。
3. 登录失败给出明确原因（账号或密码错误 / 账号被禁用 / 服务不可达），不泄露账号是否存在。

### FR-03 注册
1. 用户名 + 显示名 + 密码，直接创建，无验证码、无邀请码。
2. **不受站点注册开关限制**：无论站点后台是否关闭注册，客户端始终显示注册入口并可成功注册（已确认）。
3. 注册成功后自动登录并进入主界面。

### FR-04 游客模式
1. 一键生成游客身份，无需填写任何信息。
2. 游客可进入房间、说话、聊天、看共享；不可创建频道、不可开播。
3. 游客身份关闭软件后作废，下次进入重新生成。

### FR-05 社交登录
1. 支持 Google / GitHub / Steam 三种，且仅这三种。
2. 点击后用系统默认浏览器完成授权，**不出现手动粘贴回调地址的弹窗**。
3. 授权完成自动回到软件并登录；失败回到软件并给出可读错误。

### FR-06 频道
1. 未登录也能看到公开频道列表（名称、在线人数、是否需要密码）。
2. 登录后看到全部可见频道，包括自己的私有频道。
3. 支持创建 / 重命名 / 删除频道（游客不可创建）；支持为频道设置访问密码。
4. 支持为频道配置自建后端（地址、端口、TLS 开关），并测试连通性。
5. 频道列表支持搜索、最近访问排序。

### FR-07 房间音频
1. 加入房间显示连接进度，失败可重试；离开房间立即释放麦克风。
2. 麦克风开关、闭麦（deafen，同时静音输出）、挂断。
3. 输入/输出设备选择，切换后立即生效并持久化。
4. 降噪 / 回声消除 / 自动增益三个开关。
5. 噪声门限（VAD）滑杆 + 实时电平表；语音激活与按键说话（PTT）可切换，PTT 支持自定义按键。
6. 逐人音量调节；单人放大监听（只放大某一个人）。
7. 连接质量指示：RTT、码率、丢包/连接状态。
8. 启动后自动回到上次所在频道（可关闭）。
9. 加入/离开提示音，可关闭。

### FR-08 聊天
1. 房间内实时文字聊天，显示昵称、头像、时间。
2. 附件发送与下载：单文件 ≤ 8 MB（与站点一致），下载显示进度、可取消、支持断点续传。
3. 未读徽章：不在该频道时收到消息，频道项显示未读数；移动端聊天为抽屉。
4. 本地保留最近 200 条/频道，重启可见；服务端不存历史（与站点一致）。

### FR-09 屏幕共享
1. 共享屏幕/窗口，可选分辨率、帧率、码率。
2. 支持共享系统音频。
3. 观看端支持全屏与画中画（PiP）。

### FR-10 直播
1. 在房间内一键开播：摄像头或屏幕，标题必填。
2. 直播广场：列出正在直播的房间（封面、标题、主播、观看人数）。
3. 任何客户端可观看；**网页端也能观看**（网站新增直播入口与播放页）。
4. 主播可结束直播；异常断流 90 秒后自动标记结束。

### FR-11 资料与头像
1. 头像：本地选图 → 居中裁正方形 → 缩放到 256×256 → 压缩 → 上传；支持 jpg/png/webp，原图 ≤ 2 MB。
2. **不提供 URL 输入框**。
3. 修改显示名、修改密码；改密后其他所有已登录端立即失效。

### FR-12 主题与视频背景
1. 深色为默认，提供浅色。
2. 软件自有主题（不与网站那 8 套对齐），至少 4 套强调色。
3. 支持静态背景图、GIF、**视频背景**；可调不透明度、模糊、遮罩强度。
4. 视频背景在窗口失焦或最小化时暂停，降低占用。

### FR-13 成员管理
1. 成员列表显示在线状态、角色（主播/管理员/游客）。
2. 有权限者可踢出、禁言/解除禁言；操作后对方媒体立即断开。
3. 无权限时菜单项禁用并说明原因。

### FR-14 同步可见性
1. 设置页显示「上次同步时间」「待重试条数」。
2. 同步失败不阻塞使用，可手动重试。

### FR-15 更新与安装
1. 设置页提供当前版本与「检查更新」（沿用现有安装包入口）。
2. 更新失败不影响当前版本运行。

## 1.4 非功能需求

| 项 | 指标 |
|---|---|
| 冷启动到主界面 | ≤ 1.5 s（SSD / Windows 11） |
| 已登录内容首屏 | ≤ 800 ms（先用缓存渲染，再刷新） |
| 加入房间到出声 | ≤ 2.5 s（同城网络） |
| 聊天端到端 | ≤ 300 ms（同区域） |
| 内存 | 空闲 ≤ 350 MB；4 人房间 ≤ 700 MB |
| 安装包 | Windows ≤ 60 MB；Android ≤ 40 MB |
| 平台 | Windows 10 1809+ / 11；Android 8.0+ |
| 无障碍 | 键盘可达、焦点可见、正文对比度 ≥ 4.5:1 |
| 语言 | 仅简体中文 |
| 隐私 | 磁盘不存明文密码；令牌存系统安全存储；日志不记令牌 |

## 1.5 验收标准（Given / When / Then）

**AC-01** Given 已登录且令牌有效，When 启动软件，Then 1.5 秒内显示频道列表且不出现登录页。

**AC-02** Given 未登录，When 启动软件，Then 显示上次缓存的频道列表（灰态）与登录入口，且不阻塞其他界面操作。

**AC-03** Given 未登录，When 点击任一灰态频道，Then 弹出登录面板且不发起连接。

**AC-04** Given 站点注册开关为关闭，When 打开登录面板，Then 仍显示「注册」入口，且提交后可成功创建账号并自动登录。

**AC-05** Given 输入正确账号密码，When 提交登录，Then 返回 200 并进入主界面，重启后无需再次输入密码。

**AC-06** Given 输入错误密码，When 提交登录，Then 返回统一错误文案，且不提示账号是否存在。

**AC-07** Given 已登录，When 在其他端修改密码，Then 本端下一次请求返回 401 并跳转内部登录，且不丢失本地缓存。

**AC-08** Given 点击 Google 登录，When 系统浏览器完成授权，Then 软件自动获得会话并进入主界面，全程无手动粘贴回调地址。

**AC-09** Given 点击游客进入，When 生成完成，Then 可在 30 秒内进入频道并说话。

**AC-10** Given 未登录，When 请求公开频道列表，Then 返回至少包含 id、名称、在线数的列表（不含私有频道）。

**AC-11** Given 在房间内切换输出设备，When 选择新设备，Then 200 ms 内声音从新设备输出，且重启后仍使用该设备。

**AC-12** Given 开启 VAD，When 环境噪声低于门限，Then 电平表显示低于门限且不发送音频。

**AC-13** Given 房间内 3 人，When 对某人拖动音量到 0，Then 仅该人静音，其他人不受影响。

**AC-14** Given 已开启自动回房，When 重启软件并登录，Then 自动加入上次频道。

**AC-15** Given 向频道发送 9 MB 附件，When 提交，Then 本地即拒绝并提示上限 8 MB，不发起上传。

**AC-16** Given 不在某频道，When 该频道来消息，Then 该频道项显示未读数且总数正确。

**AC-17** Given 关闭软件再打开，When 进入同一频道，Then 能看到最近 200 条本地缓存消息。

**AC-18** Given 共享屏幕并勾选系统音频，When 观看端加入，Then 能同时听到系统音频与麦克风。

**AC-19** Given 主播开播，When 打开网页端直播页，Then 5 秒内能看到画面与声音。

**AC-20** Given 主播断网 90 秒，When 超时，Then 直播列表标记为已结束。

**AC-21** Given 选择 3 MB 的 PNG 作为头像，When 确认，Then 上传成功且服务端返回 256×256 资源。

**AC-22** Given 打开头像设置，When 查看界面，Then 不存在 URL 输入框。

**AC-23** Given 设置视频背景，When 切换到其他窗口，Then 视频暂停；返回时恢复播放。

**AC-24** Given 有禁言权限，When 禁言某成员，Then 对方 2 秒内无法发布音频且界面显示已禁言。

**AC-25** Given 控制平面不可达，When 启动软件，Then 仍可用缓存进入界面并提示「同步暂不可用」，不白屏。

## 1.6 边界与异常

| 场景 | 期望行为 |
|---|---|
| 网站或控制平面不可达 | 用缓存渲染；顶部提示；自动重试（1s→8s 退避） |
| LiveKit 节点不可达 | 房间页显示错误 + 重试，不返回主界面 |
| 令牌过期 | 静默刷新；刷新失败才显示内部登录 |
| 频道被删除 | 房间内提示并退出到列表 |
| 房间满员/密码错误 | 明确文案，不自动重试 |
| 同时两处登录 | 允许；以最后登录为准，均保持有效直到改密 |
| 附件超限/类型不支持 | 本地拦截并说明 |
| 消息超长 | 输入框限制 2000 字，超出禁用发送 |
| 时区/时钟偏差 | 消息时间以服务端时间为准，偏差 > 5 分钟时提示校准 |

---

# 2. Plan（技术方案）

## 2.1 组件与数据流

```
Flutter 客户端
  ├─ HTTPS ──> 新 Worker 控制平面（D1 镜像）  ←─ 内部同步 ─→  网站 Worker（D1 权威）
  │                  └─ 登录 / 令牌签发 / 同步状态
  ├─ HTTPS ──> 网站 Worker（Bearer 互信 JWT）  ──> Durable Object（成员/聊天）
  └─ WebRTC ─> LiveKit 节点 wss://voice.zfsnnb.dpdns.org（房间名 = channelId）
```

关键事实（已实测）：
- 网站 LiveKit 令牌：HS256，`sub = user.id`、`video.room = channelId`、`exp = +3600`、`canPublish/canSubscribe/canPublishData`（`src/voice-realtime.js:242-267`）。客户端必须复用同一房间名才能与网页同房。
- 聊天存 Durable Object 内存，仅保留最近 50 条（`src/voice-room.js:38,91`），**不落库**。
- `GET /api/voice/channels` 需要登录（`voice-realtime.js:331`）；`GET /api/voice/bootstrap` 可匿名。
- 头像走 `PATCH /api/voice/me` 的 `avatar` 字段（data URL），服务端 `parseAvatar` 限制 2 MB，存 R2 `voice/avatars/<id>.<ext>`。
- 聊天附件上限 8 MB（`voice-auth.js:64`）。
- 社交登录已实现 Google / GitHub / Steam；Steam OpenID 默认开启，Google/GitHub 需配置 secrets。当前回调固定回网站域名并写 HttpOnly Cookie，桌面端拿不到令牌。

## 2.2 双写镜像（B 方案）

### 2.2.1 主从
- **权威源**：网站 `zfsn-db`（`voice_users` / `channels` / `channel_settings` / `self_hosted_servers`）。
- **镜像**：`zfvoice-control-plane` D1（`accounts` / `channels` / `channel_settings` / `servers`）。
- 客户端**写操作一律先打网站**（频道、资料、密码、头像），只有登录/注册/游客/令牌签发走镜像（为了绕开验证码与邀请码）。
- 镜像通过事件 + 定时对账保持与网站一致。

### 2.2.2 表映射

| 网站 | 镜像 | 说明 |
|---|---|---|
| `voice_users` | `accounts` | 同 `id`；密码记录保持 `pbkdf2-*` 原格式 |
| `channels` | `channels` | 同 `id`；`server_id` 固定为默认服务器 |
| `channel_settings` | `channel_settings` | 1:1 |
| `self_hosted_servers` | `servers` | 1:1，用于「自建后端」展示 |
| — | `sync_events` | 幂等事件表 |
| — | `sync_pending` | 失败重试队列 |

### 2.2.3 事件与对账

1. **实时钩子**：网站写操作成功后 `ctx.waitUntil(pushSyncEvent(event))` → `POST <mirror>/internal/sync/event`，HMAC-SHA256 签名（`X-ZF-Timestamp` + `X-ZF-Signature`）。
2. **离线对账**：镜像 cron（现为 `*/10 * * * *`）先 `GET <site>/api/internal/sync/snapshot?since=<cursor>` 拉增量，再 `POST <site>/api/internal/sync/apply` 回写客户端侧新建的账号（注册/游客）。
3. **幂等**：事件按 `eventId` 去重；写入按 `id + updated_at` 比较，旧版本直接丢弃。
4. **冲突**：`updated_at` 大者胜；同毫秒以网站为准。
5. **失败**：指数退避 5 次（2s/8s/32s/2min/10min），仍失败进 `sync_pending`，设置页可见并可手动重试。
6. **删除**：软删 `deleted_at`，30 天后物理清理。

### 2.2.4 同步时序（登录一次后）

```
客户端 → 镜像: POST /v1/auth/login（校验 accounts，不经过验证码）
镜像   → 客户端: { token(30d), user }
客户端 → 网站: GET /api/voice/bootstrap（Bearer）
网站   → 客户端: { user, channels, settings, capabilities }
客户端 → 网站: WS /api/voice/room/<channelId>（Bearer）
客户端 → 网站: POST /api/voice/rtc/livekit-token → 连 LiveKit
```

## 2.3 认证与令牌

### 2.3.1 网站侧：接受互信 JWT
- 在 `src/voice-auth.js` 的 `requireUser` / `optionalUser` 前增加 Bearer 分支；校验 HS256、`iss`、`exp`、`ep`（令牌纪元）。
- claims：`{iss:"zfvoice", sub:userId, role, name, ep, iat, exp, jti}`。
- 共享密钥 `VOICE_TRUST_SECRET`（32 字节随机），网站与镜像各配一份；轮换期支持 `VOICE_TRUST_SECRET_PREV` 双密钥并存 7 天。
- `voice_users` 新增 `token_epoch`：改密/封禁时 +1，旧令牌立即 401（满足「改密后其他端全部失效」）。
- 现有 Cookie 登录完全保留，互不影响。

### 2.3.2 客户端令牌
- 镜像签发，有效期 30 天，每次 `bootstrap` 滑动续期到 30 天。
- 存储：Windows Credential Manager / Android Keystore（`flutter_secure_storage`）。
- 只存令牌，不存明文密码。

### 2.3.3 游客
- 客户端 `POST /v1/auth/guest` → 镜像创建 `role=guest` 账号（随机 id、随机昵称）→ 同步事件写回网站。
- 游客账号 24 小时无活动由镜像 cron 清理。

### 2.3.4 社交登录
- 网站新增 `return_to` 支持：仅允许 `http://127.0.0.1:<port>/zfvoice/callback`（端口 49152–65535），其它值一律拒绝。
- 授权完成后网站生成一次性 `code`（60 秒、单次、绑定 provider + userId），302 到回环地址。
- 客户端 `POST /api/voice/social/exchange {code}` 换取客户端令牌。
- schema：`client_auth_codes(code PK, user_id, provider, expires_at, used_at)`。

## 2.4 网站侧改动清单（逐文件，改动均不触及媒体链路）

| 文件 | 改动 | 规模 |
|---|---|---|
| `src/voice-auth.js` | `requireUser`/`optionalUser` 支持 Bearer；新增 `POST /api/voice/social/exchange`；新增内部同步端点 `GET /api/internal/sync/snapshot`、`POST /api/internal/sync/apply`；改密时 `token_epoch += 1` | 中 |
| `src/voice-sync.js`（新） | 事件构造、HMAC 签名、推送、游标、增量查询 | 中 |
| `src/index.js` | 挂载 `/api/internal/sync/*`、`/api/voice/social/exchange` | 小 |
| `src/voice-realtime.js` | `GET /api/voice/channels` 改 `optionalUser`（未登录仅返回 `visibility='public'` 且不含密码哈希）；房间 WebSocket 接受 Bearer 头 | 小 |
| `src/voice-social.js` | `startSocialLogin` 支持 `return_to` 白名单；callback 完成后按需 302 回环 + 一次性 code | 中 |
| `src/voice-live.js`（新） | 直播：列表 / 开播登记 / 结束 / 观众令牌 | 中 |
| `voice/live.html`、`voice/live.js`（新） | 网页端直播广场与播放页（复用 `vendor/livekit-client.umd.js`） | 中 |
| `voice/index.html` | 导航加入「直播」入口 | 小 |
| `schema/0015_voice_live.sql`（新） | `live_streams(id, owner_id, channel_id, title, cover_ref, status, started_at, ended_at, viewer_peak)` | 小 |
| `schema/0016_voice_client.sql`（新） | `voice_users.token_epoch`、`client_auth_codes`、`sync_cursor` | 小 |
| `src/site-settings.js` / 后台 | 新增开关 `allowUserLive`（默认开）、`allowGuestLogin`（已有则复用） | 小 |

## 2.5 客户端架构

- Flutter 3.24.5 / Dart 3.5.4（现有唯一可用工具链）。**2026-12-31 UI 重做轮更新**：工具链已升级到 Flutter 3.50.3 / Dart 3.14.3，客户端依赖 `prism_ui`（FlClash 的 UI 库）+ 官方 `material_ui`（`flutter/material.dart` 自 3.47 起弃用，全仓库改用 `material_ui`），因此要求 Flutter ≥ 3.47。
- 目录：`lib/{app,core,design,ui,features/{auth,channels,room,chat,live,profile,settings,sync}}`。
- 状态管理：沿用 `ChangeNotifier + InheritedNotifier`，不引入第三方状态库（降低与旧版 SDK 的冲突风险）。`[ASSUMPTION: 现有项目用 ChangeNotifier，未引入 riverpod/bloc — Impact: MEDIUM]`
- 网络：`package:http`；WebSocket 用 `dart:io`，心跳 20 s，断线指数退避 1 s→8 s。
- 本地库：`sqflite`（Android）+ `sqflite_common_ffi`（Windows）。
- 安全存储：`flutter_secure_storage`。
- 图片：`image`（纯 Dart 解码/居中裁方形/缩放/编码）+ `file_selector`（Windows）/`image_picker`（Android）。
- 视频背景：`video_player` + `video_player_win`（Windows 走系统 Media Foundation；Android 走 `video_player_android`）。media_kit 已于 2026-12-27 移除（包体 94.0 → 47.2 MB），初始化失败时回退静态图背景。
- 窗口：`window_manager`（自定义标题栏、无边框、圆角阴影）。
- 字体：打包 `HarmonyOS_Sans_SC`（Regular/Medium/Bold）+ `JetBrainsMono`（Regular），约 6–8 MB，可用 fonttools 子集化压到 2 MB 内。
- 依赖准入规则：每个新包先在 3.24.5 上 `pub add` 验证，冲突则替换，不允许为了新包升级 Flutter。

## 2.6 UI 设计系统（FL Clash 级）

### 2.6.1 令牌

| 类别 | 值 |
|---|---|
| 背景 | `#0B0C10` |
| 卡片 | `#14161C`，浮层 `#1B1E26` |
| 描边 | `rgba(255,255,255,0.08)` |
| 主文字 | `#E8EAF0`，次文字 `#9AA1AE` |
| 强调色 | 默认 `#6E8BFF`；可选青 `#35D0BA`、紫 `#A78BFA`、橙 `#FF9F45`、绿 `#3DDC97` |
| 语义色 | 在线 `#3DDC97`、离开 `#FFB020`、错误 `#FF5C5C`、直播中 `#FF3B5C` |
| 间距 | 4 / 8 / 12 / 16 / 24 / 32 |
| 圆角 | 10 / 14 / 20 / 28 |
| 字号 | 11 / 13 / 15 / 17 / 22 / 28，行高 1.45 |
| 动效 | 标准 200 ms `easeOutCubic`；强调 240 ms `Cubic(0.2,0,0,1)`；进入 fade + 8 px 位移；列表 stagger 40 ms；按压 scale 0.98 / 120 ms；面板 260 ms；`disableAnimations` 时全为 0 ms |

### 2.6.2 组件库（自建，禁止裸露 Material 默认控件）

`ZFWindowBar`、`ZFSidebar`、`ZFChannelTile`、`ZFAvatar`（在线环/直播环）、`ZFBadge`、`ZFToggle`、`ZFMeter`（电平表）、`ZFSlider`、`ZFSheet`、`ZFDialog`、`ZFToast`、`ZFSkeleton`、`ZFEmptyState`、`ZFTooltip`、`ZFVideoBackground`、`ZFMemberTile`、`ZFMessageBubble`。

### 2.6.3 布局
- 桌面：三段式 —— 240 px 频道栏 ｜ 主区（房间成员网格 / 直播广场）｜ 320 px 聊天（可折叠）；顶部为自绘标题栏 + 搜索 + 麦克风/网络/延迟状态条。
- 移动：底部 4 Tab（频道 / 房间 / 聊天 / 我的），聊天为抽屉。

## 2.7 本地数据模型

```
channels_cache(id TEXT PK, name, online INT, need_password INT, visibility,
               backend_host, backend_port, backend_tls, updated_at INT)
messages_cache(channel_id TEXT, msg_id TEXT, sender_id, sender_name, kind,
               body, file_id, created_at INT, PRIMARY KEY(channel_id, msg_id))
settings(key TEXT PK, value TEXT)
sync_state(k TEXT PK, v TEXT)   -- cursor / last_sync_at / pending_count
```

消息缓存按频道保留 200 条，超出按 `created_at` LRU 删除。

## 2.8 API 契约（新增 / 修改）

| 方法 | 路径 | 鉴权 | 说明 |
|---|---|---|---|
| POST | `/v1/auth/login` | 无 | 镜像登录，返回 30 天令牌 |
| POST | `/v1/auth/register` | 无 | 镜像注册（无验证码/邀请码） |
| POST | `/v1/auth/guest` | 无 | 创建游客 |
| GET | `/v1/auth/me` | Bearer | 当前用户 |
| GET | `/api/voice/channels` | 可选 Bearer/Cookie | **改**：未登录返回公开频道 |
| GET | `/api/voice/bootstrap` | 可选 | 已有，返回 channels 需登录态 |
| POST | `/api/voice/channels` | Bearer | 已有 |
| PATCH | `/api/voice/me` | Bearer | 已有，含 `avatar` data URL |
| POST | `/api/voice/password` | Bearer | 已有，成功后 `token_epoch += 1` |
| POST | `/api/voice/social/{provider}/start?return_to=` | 无 | **改**：支持回环回调 |
| POST | `/api/voice/social/exchange` | 无 | **新**：一次性 code 换令牌 |
| GET | `/api/voice/live` | 可选 | **新**：直播列表 |
| POST | `/api/voice/live` | Bearer | **新**：开播登记 |
| POST | `/api/voice/live/{id}/token` | Bearer | **新**：观众令牌（仅订阅） |
| PATCH | `/api/voice/live/{id}` | Bearer | **新**：结束直播 |
| GET | `/api/internal/sync/snapshot?since=` | HMAC | **新**：增量导出 |
| POST | `/api/internal/sync/apply` | HMAC | **新**：镜像回写 |
| POST | `/api/internal/sync/event`（镜像侧） | HMAC | **新**：接收实时事件 |

## 2.9 直播方案

- 开播：客户端 `POST /api/voice/live` 得 `{liveId, room:"live-"+liveId}`；再 `POST /api/voice/rtc/livekit-token`（携带 `room` 覆盖）取得可发布令牌；用 `livekit_client` 发布摄像头或屏幕 + 麦克风。
- 观看：客户端/网页 `POST /api/voice/live/{id}/token` 取仅订阅令牌，订阅 `room`。
- 隔离：直播房间前缀 `live-`，与语音 `channelId` 不冲突。
- 规格：默认 720p30 / 2500 kbps / Opus 64 kbps；可选 1080p30 / 4000 kbps。
- 上限：每人同时 1 路；单场观众软上限 **20**（受节点上行带宽限制，超限提示）。
- 不做：录制、连麦、弹幕。

## 2.10 测试策略

| 层 | 内容 |
|---|---|
| 单元 | JWT 校验与 `token_epoch`、同步幂等/冲突、消息 LRU、头像居中裁剪尺寸、HMAC 校验 |
| Worker | 沿用 `node --test`（现有 202 项）；新增同步与直播用例；`docs/contracts` 契约测试 |
| 客户端 | `flutter test`（现有 369 项）+ 新增状态与缓存测试；`flutter analyze` 零告警 |
| 集成 | 登录→bootstrap→进房→聊天→断网重连→改密踢出 全链路脚本 |
| 真机 | Windows 10/11；Android 12/14；双人同房语音；双端直播互看 |
| 回归 | 每轮改动必须跑 `tools\windows-build.ps1` 产出可用包 |

## 2.11 安全与隐私

- `VOICE_TRUST_SECRET` / 同步 HMAC 密钥：32 字节随机，存 wrangler secret 与网站 env，90 天轮换、双密钥并存 7 天。
- 内部端点额外校验时间戳（±5 分钟）与 IP 白名单（可选）。
- CORS 仅允许 `https://zfsnnb.dpdns.org` 与客户端（非浏览器不受 CORS 限制，但需限制 `Origin` 缺失场景的内部路由）。
- 头像/附件校验 MIME + 魔数；不信任扩展名。
- 日志脱敏：不记录令牌、密码、完整 IP。

---

# 3. Task Breakdown

> 复杂度：S / M / L。每个任务可在一个 agent 会话内完成并独立验收。

## M0 站点侧地基

| # | 任务 | 依赖 | 验收 | 复杂度 |
|---|---|---|---|---|
| 1 | 新增 `schema/0016_voice_client.sql`：`token_epoch`、`client_auth_codes`、`sync_cursor`，本地与远端迁移均通过 | — | 迁移后 `voice_users` 有 `token_epoch` 默认 0；重复执行不报错 | S |
| 2 | `requireUser`/`optionalUser` 支持 Bearer JWT（含 `ep` 校验） | 1 | 用合法 JWT 调 `/api/voice/me` 返回 200；`ep` 不匹配返回 401；Cookie 登录不受影响 | M |
| 3 | 新增 `src/voice-sync.js` + `/api/internal/sync/snapshot|apply`，HMAC 校验 | 1 | 错误签名返回 403；正确签名返回增量；`since` 游标生效 | M |
| 4 | 写操作挂 `pushSyncEvent`（注册/改密/资料/头像/频道增删改/自建后端） | 3 | 每次写操作产生一条事件，镜像收到且幂等 | M |
| 5 | `GET /api/voice/channels` 改匿名可读（仅公开频道） | 1 | 未登录返回 200 且不含私有频道与密码字段 | S |
| 6 | 房间 WebSocket 接受 Bearer 头 | 2 | 客户端仅带 Bearer 可收到成员与聊天消息 | S |
| 7 | `startSocialLogin` 支持 `return_to` 白名单 + 一次性 code + `/social/exchange` | 1,2 | 非法 return_to 返回 400；合法流程可换到令牌；code 二次使用返回 400 | M |
| 8 | 直播后端：`voice-live.js` + 表 + 令牌接口 | 1,2 | 开播/列表/结束/观众令牌四条链路 200；无权限返回 403 | M |
| 9 | 网页端直播页 `voice/live.html` + `live.js` + 首页入口 | 8 | 网页能看到直播列表并播放；结束直播从列表消失 | M |

## M1 客户端骨架与设计系统

| # | 任务 | 依赖 | 验收 | 复杂度 |
|---|---|---|---|---|
| 10 | 依赖准入：逐包在 3.24.5 验证并锁版本 | — | `flutter pub get` 成功，`flutter analyze` 零告警 | M |
| 11 | 设计令牌 + 主题（深/浅 + 4 强调色） | 10 | 切换主题所有已实现页面同步变化 | S |
| 12 | 组件库 12 个基础组件 + 组件预览页 | 11 | 预览页可逐项查看；无 Material 默认样式裸露 | L |
| 13 | 自绘标题栏 + 三段式外壳 + 移动 4 Tab | 12 | Windows 可拖动/最小化/关闭；窗口尺寸记忆 | M |
| 14 | 字体打包与子集化 | 10 | 中英文数字显示正常，安装包增量 < 3 MB | S |
| 15 | 动效规范落地（页面转场、列表 stagger、按压、面板） | 13 | 关闭系统动画时全部瞬时完成 | M |

## M2 认证与同步

| # | 任务 | 依赖 | 验收 | 复杂度 |
|---|---|---|---|---|
| 16 | 安全存储 + 令牌生命周期（保存/读取/刷新/清除） | 10 | 重启免登录；清空后回到未登录态 | M |
| 17 | 登录/注册面板（内部弹出，无验证码/邀请码） | 16 | AC-04/05/06 通过 | M |
| 18 | 未登录态：缓存频道灰态 + 登录引导 | 17,22 | AC-02/03 通过 | S |
| 19 | 游客登录 | 17 | AC-09 通过 | S |
| 20 | 社交登录（系统浏览器 + 127.0.0.1 回环 + 交换） | 7,17 | AC-08 通过 | M |
| 21 | 改密与踢出（401 处理 + 提示） | 17 | AC-07 通过 | S |
| 22 | 同步状态页与手动重试 | 3,4 | AC-25 通过 | S |

## M3 频道与房间音频

| # | 任务 | 依赖 | 验收 | 复杂度 |
|---|---|---|---|---|
| 23 | 频道列表/搜索/最近访问/创建/重命名/删除 | 17,22 | 增删改在网页与客户端双向可见 | M |
| 24 | 频道密码与自建后端（host/port/tls + 连通性测试） | 23 | 错误配置给出可读错误 | M |
| 25 | 进房/退房/重试 + LiveKit 连接（复用 channelId 房间名） | 23 | 与网页同房可见彼此 | M |
| 26 | 麦克风、闭麦、挂断、提示音 | 25 | AC-11 前置条件达成 | M |
| 27 | 设备选择与持久化 | 26 | AC-11 通过 | M |
| 28 | 降噪/回声/AGC + VAD 门限 + 电平表 + PTT | 27 | AC-12 通过 | L |
| 29 | 逐人音量 + 单人放大 + 质量指示 | 26 | AC-13 通过 | M |
| 30 | 自动回房 | 25 | AC-14 通过 | S |

## M4 聊天 / 共享 / 成员

| # | 任务 | 依赖 | 验收 | 复杂度 |
|---|---|---|---|---|
| 31 | 聊天实时收发 + 本地 200 条缓存 | 25 | AC-17 通过 | M |
| 32 | 附件上传/下载（进度、取消、续传、8 MB 限制） | 31 | AC-15 通过 | M |
| 33 | 未读徽章 + 移动端抽屉 | 31 | AC-16 通过 | S |
| 34 | 屏幕共享（分辨率/帧率/码率/系统音频/PiP/全屏） | 25 | AC-18 通过 | L |
| 35 | 成员列表 + 踢出/禁言（复用控制平面 `livekit_admin`） | 25 | AC-24 通过 | M |

## M5 直播

| # | 任务 | 依赖 | 验收 | 复杂度 |
|---|---|---|---|---|
| 36 | 开播（摄像头/屏幕 + 标题） | 8,25,34 | 开播后网页端 5 秒内可见 | M |
| 37 | 直播广场（列表/封面/人数/搜索） | 8,13 | 列表实时刷新 | M |
| 38 | 观看端（订阅 + 全屏 + 弱网降级） | 36 | AC-19 通过 | M |
| 39 | 断流检测与自动结束 | 36 | AC-20 通过 | S |

## M6 打磨与发布

| # | 任务 | 依赖 | 验收 | 复杂度 |
|---|---|---|---|---|
| 40 | 主题背景（静态/GIF/视频 + 不透明度/模糊/遮罩/失焦暂停） | 11,13 | AC-23 通过 | M |
| 41 | 头像全流程（选图→居中裁方形→256→压缩→上传） | 17 | AC-21/22 通过 | M |
| 42 | 全链路测试 + 性能预算核对 | 全部 | 内存、启动、进房耗时达标 | M |
| 43 | Windows 构建（`tools\windows-build.ps1`）+ Android 构建 | 42 | 产物可启动，8 秒无崩溃 | S |
| 44 | 文档与移交（README、本规格、变更说明） | 43 | 文档与实现一致 | S |

---

# 4. Assumptions to Review

1. **客户端永远可注册**（已确认）—— 站点 `registrationOpen=false` 时客户端仍可注册，镜像端点忽略该开关。影响 LOW（只影响镜像注册端点的一处判断）。
2. **账号/频道写入先打网站，仅登录注册走镜像** —— 影响 HIGH。若改为全部走镜像再回写，冲突面会显著变大。
3. **`token_epoch` 作为改密踢出机制** —— 影响 MEDIUM。若不接受改表，可改为令牌黑名单表，成本更高。
4. **社交登录只做 Google/GitHub/Steam 且需要网站支持回环回调** —— 影响 HIGH。不做网站改动就无法在桌面端完成授权。
5. **聊天只保留本地 200 条、服务端零存储** —— 影响 MEDIUM。若之后要跨设备历史，需要网站新增消息表。
6. **直播观众软上限 20、单路开播**（已确认）—— 取决于 LiveKit 节点带宽，超出提示。
7. **直播房间前缀 `live-`** —— 影响 LOW。
8. **客户端不提供管理后台功能**（频道上限、用户封禁等仍在网页后台）—— 影响 MEDIUM。
9. **视频背景 Windows 用 `media_kit`** —— 影响 MEDIUM。若与 3.24.5 不兼容则退化为 GIF/抽帧。
10. **状态管理沿用 ChangeNotifier，不引入 riverpod/bloc** —— 影响 LOW。
11. **仅简体中文，不做多语言** —— 影响 LOW。
12. **游客账号 24 小时清理** —— 影响 LOW。

---

# 5. 明确不做（Non-goals）

1. Web / H5 端、任何形式的网页部署。
2. 图形验证码、邀请码、Turnstile。
3. 头像 URL 输入。
4. 「社区服务器 / 一人一服 / 公开服务器目录」多租户模型（沿用网站的单站点多频道模型）。**注：现有代码已实现该模型，按本需求默认隐藏/移除，开工前逐项确认（见附录 B）。**
5. OAuth 手动粘贴回调地址。
6. 直播录制、连麦、弹幕。
7. 跨设备聊天历史（服务端不存消息）。
8. **客户端内置管理后台（已确认不做）**：频道上限、用户封禁、邀请码生成、站点设置等一律只在网页后台；客户端仅保留房间内踢出/禁言这一项管理动作。

---

# 附录 A 现状基线：已完成能力清单

> 本章记录 `D:\ZF-voice` 现有代码**已经实现**的东西，作为「全量需求」的已完成部分。
> 状态说明：✅ 已完成可直接复用 ｜ 🟡 部分完成需改造 ｜ ⚠️ 与新定位冲突，需停用或重做。

## A.1 客户端（Flutter 3.24.5 / Dart 3.5.4）

代码位置 `client\lib\`，测试：`flutter test` **369 项通过**，`flutter analyze` 零告警。

| 模块 | 已实现内容 | 对应需求 | 状态 / 处理 |
|---|---|---|---|
| 启动与路由 | `app.dart`：`MaterialApp` + 路由；**未登录直接渲染 `AuthPage`（登录墙）** | FR-01 | ⚠️ 必须改为免登录墙 |
| 账号认证 | `ui\auth_page.dart`、`features\control_plane\auth_api.dart`、`session_store.dart`：账号密码登录/注册、令牌持久化 | FR-02 / FR-03 | 🟡 去掉验证码/邀请码逻辑（本就没有）、加「记住我」、接入镜像登录 |
| 社交登录 | `ui\oauth_dialog.dart`（手动粘贴回调地址）、`oauth_identities_page.dart`、`oauth_api.dart` | FR-05 | ⚠️ 手动回调弹窗要删；改为系统浏览器 + 回环 |
| 会话管理 | `ui\sessions_page.dart`：多端会话列表与下线 | FR-02 辅助 | ✅ 保留 |
| 服务器 | `servers_page.dart`（公开目录、搜索、最近访问、通过 ID 打开、**我的服务器分区 + 离线徽标**）、`server_detail_page.dart`、`server_members_page.dart` | FR-06 | ⚠️ 多租户模型与新定位冲突，默认隐藏/移除 |
| 频道 | `channels_controller.dart`、`channel_settings_page.dart`、`channels_api.dart`：列表、创建、改名、删除、描述 | FR-06 | 🟡 改为对接网站频道模型；补匿名可读与灰态 |
| 语音房间 | `voice_room_panel.dart`(34KB)、`voice_room_controller.dart`(37KB)、`livekit_voice_gateway.dart`(20KB)、`voice_settings.dart`、`voice_sound_player.dart`：LiveKit 连接/重连、成员状态、麦克风开关、逐人音量、设备选择、PTT、屏幕共享（分辨率/帧率/码率）、连接质量、进出提示音 | FR-07 / FR-09 | 🟡 缺闭麦、VAD 电平表、单人放大、系统音频、PiP、自动回房 |
| 聊天 | `chat_controller.dart`、`chat_unread_tracker.dart`、`attachment_controller.dart`(25KB)、`attachments_api.dart`、`message_export.dart`：实时消息、未读跟踪、分块上传、进度、取消、Range 断点续传、SHA-256 校验 | FR-08 | 🟡 附件上限沿用 5 GB，与网站 8 MB 冲突；历史策略要改 |
| 直播 | `livestreams_page.dart`（广场）、`livestream_watch_page.dart`、`livestream_requests_page.dart`、`livestreams_controller.dart`、`livestreams_api.dart` | FR-10 | ⚠️ 目前走控制平面，未接 LiveKit；需重做为客户端内推 + 网页可看 |
| 资料 | `profile_page.dart`、`profile_api.dart`：改显示名、**头像仅支持填 URL** | FR-11 | ⚠️ 头像必须改本地选图上传 |
| 设置 | `settings_page.dart`(29KB)：主题模式、强调色、减少动画、提示音、PTT、默认画质、帮助、版本、API 基址、会话到期、诊断复制、安装包下载、自定义背景 | FR-12 / FR-14 / FR-15 | 🟡 扩为自有主题 + 视频背景 + 同步状态 |
| 外观背景 | `appearance_controller.dart`、`app_background.dart`：本地图片/GIF、不透明度、模糊 | FR-12 | 🟡 缺视频背景、缺多主题 |
| 更新 | `update_checker.dart`、`semantic_version.dart` | FR-15 | ✅ 保留 |
| 主机与本地管理 | `host_status\*`、`local_management\*`（本机 IPC 状态） | — | ⚠️ 独立平台遗留，本地版可移除 |
| 基础设施 | `core\`：配置、运行时基址、错误映射、日志、URL 打开、时间/字节格式化 | 全局 | ✅ 保留 |
| 外壳 | `home_shell.dart`、`guide_page.dart`、`placeholder_pages.dart`、`widgets\`（`async_section`、`user_profile_dialog`） | FR-01 | 🟡 需整体重做为 FL Clash 级外壳 |

## A.2 控制平面（Cloudflare Worker + D1）

代码位置 `control-plane\worker\`，测试：`node --test` **202 项通过**，契约测试 8/8。

| 域 | 已实现 | 状态 / 处理 |
|---|---|---|
| 认证 | `routes/accounts.js`：注册/登录/会话/密码/角色校验，PBKDF2（sha512 旧格式自动升级 sha256） | ✅ 保留，作为镜像登录层 |
| 服务器 | `routes/servers.js`(50KB)：多租户服务器、成员、角色、限额、`GET /v1/servers/mine` | ⚠️ 新定位下停用或仅保留默认服务器 |
| 频道 | `routes/channels.js`(35KB)：频道增删改、成员 | 🟡 改造为网站频道镜像 |
| 消息 | `routes/messages.js`：消息落库 + **90 天保留** | ⚠️ 与「实时 + 本地 200 条」冲突，停用 |
| 附件 | `routes/uploads.js`：分块上传、**单附件上限 5,000,000,000 字节**、断点、校验 | 🟡 保留能力，聊天入口按 8 MB |
| 资料 | `routes/profiles.js`：资料与头像引用 | 🟡 头像走网站 `PATCH /api/voice/me` |
| 社交 | `routes/oauth.js`(39KB) + `oidc`：OAuth/OIDC 状态机 | 🟡 改为回环授权码交换 |
| 直播 | `routes/livestreams.js`(29KB)：直播登记/观看申请 | ⚠️ 重做为 LiveKit 直播 |
| 媒体 | `routes/livekit.js` + `livekit_admin.js`：签发 LiveKit 令牌、踢人/禁言/封禁（Twirp） | ✅ 复用，媒体撤销正是需求的 FR-13 |
| 审计/运维 | `audit.js`、`maintenance.js`（cron `*/10` 清理）、`router.js`、`app.js` | ✅ 保留 |
| 数据 | `migrations/0001–0005`（含 `0004_account_profile_fields`、`0005_oauth_states`） | ✅ 保留，追加 0016 |
| 部署 | `https://zfvoice-control-plane.zfsn114514.workers.dev`，线上版本 `51c124fa-2cf9-44f1-90e0-cd0371f475f7` | ✅ |

## A.3 Go 主机服务

| 项 | 已实现 | 状态 |
|---|---|---|
| 二进制 | `dist\zfvoice-server.exe`（约 7.8 MB） | 🟡 本地版非必需，保留可选 |
| 运行时 | `server\internal\hostruntime\runtime_windows.go`：`ZFVOICE_LIVEKIT_EXTERNAL=1` 跳过内置 LiveKit、注入 `ZFVOICE_LIVEKIT_API_KEY/SECRET` | ✅ |
| 服务化 | `tools\host-setup.ps1` 可 `service install` 并写注册表 Environment | ✅ |

## A.4 工具链与交付

| 项 | 内容 |
|---|---|
| Windows 构建 | `tools\windows-build.ps1 -ApiBaseUrl ...`（UTF-8 带 BOM，Ninja 生成器，绕开 `flutter build windows` 卡死） |
| 主机接入 | `tools\host-setup.ps1`（登录 → 建服务器 → 绑 livekitUrl → 建频道 → 装服务） |
| 产物 | `dist\ZFVoice-Windows-Cloud\`（`zfvoice_client.exe` + DLL + `data\`） |
| 仓库 | GitHub `main`，提交 `62d0ebf` / `7b1a221` / `f07e624` |
| 媒体节点 | 复用 `D:\ZFSNwebsite\tools\livekit\livekit-server.exe`（7880/7881，隧道 `wss://voice.zfsnnb.dpdns.org`） |
| 账号迁移 | 网站 `voice_users` 27 条 → 迁移 5 个真实账号（22 个 guest 按设计跳过），旧 PBKDF2 密码可登录并自动升级 |

## A.5 P0 三项（上一轮子代理交付）

| 项 | 内容 | 状态 |
|---|---|---|
| 我的服务器 | `GET /v1/servers/mine`（离线/隐藏也返回）+ 客户端「我的服务器」分区与离线提示 | 🟡 概念可能随多租户一并移除 |
| 媒体撤销 | `livekit_admin.js`：按 D1 频道推房间名 → `RemoveParticipant` / `UpdateParticipant(canPublish)` | ✅ 直接服务 FR-13 |
| 下载界面 | 进度、取消保留 `.part`、Range 续传、SHA-256 校验、「下载到本地」 | ✅ 直接服务 FR-08 |

---

# 附录 B 现状与新定位的冲突清单（开工前逐项确认）

| # | 现状 | 新需求 | 处理方式 | 状态 |
|---|---|---|---|---|
| B-1 | 未登录直接进 `AuthPage`（登录墙） | 免登录墙，启动进主界面 | 改 `app.dart` 根路由：始终 `HomeShell`，未登录走灰态 | 已确认 |
| B-2 | 头像只能填 URL | 本地选图 → 居中裁方形 → 256 → 上传 | 重写资料页头像区，走 `PATCH /api/voice/me` | 已确认 |
| B-3 | OAuth 手动回调弹窗 | 系统浏览器 + 回环，无弹窗 | 删 `oauth_dialog.dart`，新增回环接收器 | 已确认 |
| B-4 | 聊天附件上限 5 GB 分块上传 | 网站聊天附件 8 MB | 聊天入口按 8 MB 拦截；5 GB 通道保留代码、不暴露入口 | **已按默认执行（2026-12-27）** |
| B-5 | 服务端消息落库 + 90 天保留 | 实时 + 本地 200 条，服务端不存 | 停用控制平面 `messages` 路由与 90 天清理 | 已确认（A 方案） |
| B-6 | 多租户服务器 / 一人一服 / 公开服务器目录 | 网站单站点多频道 | 移除 servers 页面/路由/导航/深链，死代码优先删除，只留「频道 + 自建后端」 | **已按默认执行（2026-12-27）** |
| B-7 | 直播走控制平面登记，未接媒体 | 客户端内推 LiveKit，网页可看 | 重做 `voice-live.js` + 客户端推流/订阅 + 网页 `live.html` | 已确认 |
| B-8 | 主题仅浅/深 + 强调色 | 软件自有 4 套主题 + 视频背景 | 扩 `appearance_controller` + 新增 `ZFVideoBackground` | 已确认 |
| B-9 | 无游客 | 真游客可进房说话 | 新增 `/v1/auth/guest` + 客户端入口 | 已确认 |
| B-10 | 缺 VAD 电平表、闭麦、单人放大、系统音频、PiP、自动回房 | 房间能力与网站全对齐 | 逐个补齐（对应 M3/M4 任务） | 已确认 |
| B-11 | 频道列表需登录 | 匿名可读 | 改网站 `GET /api/voice/channels` 为 `optionalUser` | 已确认 |
| B-12 | 主机状态 / 本地管理 IPC | 本地版不需要主机托管 | 移除或隐藏相关页面 | 低风险，可延后 |

> 说明：B-4、B-6 已于 2026-12-27 按默认决策落地，细则见下。

### B-4 落地细则（2026-12-27）

- 聊天附件维持 **8 MiB** 本地拦截：活跃聊天走 `features/chat/site_files_api.dart`，沿用 `AttachmentPolicy`（`core/config.dart` 的 `maxAttachmentBytes`）。
- 旧的 5 GB 流式分块通道（`state/attachment_controller.dart` + `features/control_plane/attachment_transfer.dart`、`attachments_api.dart`、`host_data_client.dart`、`sha256.dart`）**代码与单测保留**，但当前客户端**不暴露任何入口**（旧 `channel_page.dart` 已随 B-6 移除）。
- `AttachmentController.upload` 的本地拦截已对齐到 8 MiB（原先引用 `Contract.maxAttachmentBytes` 5 GB 与「5 GB 上限」文案一并改为策略文案）。
- 恢复入口方式：若以后要做独立「文件」功能，可重新挂载上传 UI，再放开附件大小上限；控制平面契约层保持原样。

### B-6 落地细则（2026-12-27）

- 多租户 servers 页面/路由/导航/深链从客户端移除；主产品入口 `app/zfvoice_app.dart` 本来就不引用旧链路，旧 `app.dart` 根路由与其整条 legacy 界面链一并判定为死代码删除。
- 删除的 lib 文件（详见提交清单与调查文档）：`app.dart`、`ui/` 下 servers/服务器详情/成员/旧直播目录/旧频道页/旧资料页/旧设置/会话/第三方回调/旧外壳等全部 legacy 页面，以及 `state/` 下旧 servers、livestreams、voice、chat、channels、unread、profile 控制器与 `features/servers/recent_servers_store.dart`。
- 保留项：控制平面契约层（`features/control_plane/` 的客户端、模型、API 镜像）；活跃的 `features/channels`、`features/chat`、`features/room`、`features/profile`、`features/live` 控制器与界面不受影响。
- 站点侧（`D:\ZFSNwebsite`）未做任何改动。