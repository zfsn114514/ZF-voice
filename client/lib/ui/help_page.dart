/// 帮助页：仅在用户点击主界面「？」后打开，不自动弹窗、不主动推送。
library;

import 'package:flutter/material.dart';

class HelpPage extends StatelessWidget {
  const HelpPage({super.key});

  static const List<_HelpSection> _sections = <_HelpSection>[
    _HelpSection(
      icon: Icons.person_outline,
      title: '账户与资料',
      items: <String>[
        '使用用户名和密码登录；登录失效后会回到登录页，需要重新登录。',
        '第三方登录需在设置中配置 https 回调地址：桌面端可点「在浏览器打开」直接跳转，'
            '完成授权后把完整回调 URL 粘贴回客户端；移动端请复制链接到浏览器。',
        '「资料」页可修改昵称、头像地址（https）、简介和状态消息，保存时会校验版本，'
            '遇到冲突会提示刷新后重试。',
        '「资料」页可管理登录会话：查看各设备会话、当前设备标记，并撤销其他设备的登录。',
        '「第三方账号」页可查看并关联 Google/GitHub/Steam 身份，也可解绑；'
            '若只剩第三方登录方式，解绑会被服务端拒绝。',
        '退出登录会先二次确认，确认后清除本机会话，不会删除服务器上的账户数据。',
      ],
    ),
    _HelpSection(
      icon: Icons.dns_outlined,
      title: '服务器与频道',
      items: <String>[
        '「服务器」页展示可加入的服务器；点击服务器查看频道列表。',
        '进入频道后可查看历史消息、发送消息和上传附件；'
            '消息按页加载，列表顶部可继续加载更早内容。',
        '有权限的账户可以创建服务器和频道，具体权限由控制平面返回。',
        '服务器所有者可在详情页轮换主机令牌；旧令牌立即失效，新令牌只显示一次。',
        '服务器与频道列表支持搜索和下拉刷新，服务器页会保留最近访问记录。',
        '成员管理页可按昵称或用户 ID 过滤成员，并执行角色调整、禁言、封禁与踢出；'
            '点击成员可查看其公开资料。',
      ],
    ),
    _HelpSection(
      icon: Icons.chat_bubble_outline,
      title: '聊天与消息',
      items: <String>[
        '频道内可搜索当前已加载的消息（按内容或发送者）；更早内容需先「加载更早消息」。',
        '频道成员列表中的成员可点击查看公开资料。',
        '翻阅历史时新消息会显示为顶部浮层，点击即可回到最新；回到列表顶部后未读自动清零。',
        '长按消息可复制正文或删除；右上角菜单可把当前已加载记录导出为 Markdown 或 JSON。',
        '点击他人消息可查看发送者的公开资料。',
        '导出文件写入系统文档目录下的 ZFVoice/exports，界面会提示完整路径。',
      ],
    ),
    _HelpSection(
      icon: Icons.graphic_eq_rounded,
      title: '语音房间',
      items: <String>[
        '首次加入语音需要授予麦克风权限；没有权限时面板会给出提示。',
        '语音面板可以切换麦克风与扬声器、调整降噪/回声消除/自动增益/高通滤波，'
            '也可以按住说话、单独调整成员音量和开关加入/离开提示音。',
        '连接失败或网络中断时，面板会显示失败分类和重试入口；重连期间会保留房间状态。',
      ],
    ),
    _HelpSection(
      icon: Icons.screen_share_outlined,
      title: '屏幕共享',
      items: <String>[
        '桌面端可在语音面板开始屏幕共享，支持 480p、720p、1080p 和 4K 画质。',
        '共享期间画质会锁定，停止共享后才能切换；本地和远端画面都会在面板中预览。',
        '移动端屏幕共享尚未开放，按钮会显示不支持提示。',
      ],
    ),
    _HelpSection(
      icon: Icons.attach_file,
      title: '附件',
      items: <String>[
        '附件上传采用分块方式并显示进度；上传失败会保留错误信息，便于重试。',
        '下载会先写入临时文件，完成后校验 SHA-256；中断后再次下载会从断点继续。',
        '同名文件会自动追加序号，避免覆盖已有文件。',
      ],
    ),
    _HelpSection(
      icon: Icons.live_tv_outlined,
      title: '直播',
      items: <String>[
        '服主或管理员可在直播广场的「审批」入口按服务器 ID 处理开播申请，拒绝时可填写理由。',
        '观看直播为仅订阅模式，不会上传本机麦克风或摄像头；右上角可举报违规直播。',
        '主播结束时可在直播详情中结束直播，结束后列表会自动刷新。',
      ],
    ),
    _HelpSection(
      icon: Icons.palette_outlined,
      title: '外观',
      items: <String>[
        '「设置」页可切换跟随系统/浅色/深色主题，并选择紫罗兰、青蓝、翡翠、琥珀或玫瑰强调色。',
        '低性能设备或远程桌面场景可开启「减少动画」；设置保存在本机，重启后继续生效。',
        '「自定义背景」支持本机 PNG/JPEG/WebP 与 GIF 动图，填入绝对路径后可用滑杆调不透明度与模糊；模糊为 0 即关闭这项 GPU 开销，清除后恢复主题底色。',
      ],
    ),
    _HelpSection(
      icon: Icons.help_outline,
      title: '常见问题',
      items: <String>[
        '加入语音失败：先检查麦克风权限和网络，再点击面板中的「重试」。',
        '聊天不自动刷新：房间内会通过数据通道刷新，房间外可下拉或点击刷新按钮重新加载。',
        '附件下载失败：确认磁盘空间和网络后重试，未完成的临时文件会保留用于续传。',
      ],
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Scaffold(
      key: const Key('help-page'),
      appBar: AppBar(title: const Text('帮助')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 32),
              children: <Widget>[
                Text(
                  'ZFVoice 使用帮助',
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 6),
                Text(
                  '以下内容对应当前客户端界面；功能入口以实际页面为准。',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                ),
                const SizedBox(height: 20),
                for (final _HelpSection section in _sections) ...<Widget>[
                  _HelpSectionCard(section: section),
                  const SizedBox(height: 14),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _HelpSection {
  const _HelpSection({
    required this.icon,
    required this.title,
    required this.items,
  });

  final IconData icon;
  final String title;
  final List<String> items;
}

class _HelpSectionCard extends StatelessWidget {
  const _HelpSectionCard({required this.section});

  final _HelpSection section;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(section.icon, size: 20, color: colors.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    section.title,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            for (final String item in section.items)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 7, right: 8),
                      child: Container(
                        width: 4,
                        height: 4,
                        decoration: BoxDecoration(
                          color: colors.onSurfaceVariant,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        item,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              height: 1.55,
                            ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
