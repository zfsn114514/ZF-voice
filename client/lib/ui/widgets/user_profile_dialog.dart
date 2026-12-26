/// 用户公开资料弹窗：供成员列表、聊天消息等位置复用。
library;

import 'package:flutter/material.dart';

import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';

class UserProfileDialog {
  const UserProfileDialog._();

  static Future<void> show(
    BuildContext context, {
    required AppSessionController session,
    required String userId,
  }) {
    return showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        key: const Key('member-profile-dialog'),
        title: const Text('成员资料'),
        content: SizedBox(
          width: 420,
          child: FutureBuilder<Result<UserProfile>>(
            future: session.client.profile.get(userId),
            builder: (
              BuildContext context,
              AsyncSnapshot<Result<UserProfile>> snapshot,
            ) {
              if (!snapshot.hasData) {
                return const SizedBox(
                  height: 96,
                  child: Center(child: CircularProgressIndicator()),
                );
              }
              final Result<UserProfile> result = snapshot.data!;
              if (result is ResultFailure<UserProfile>) {
                return Text(
                  '加载资料失败：${result.error.safeMessage}',
                  key: const Key('member-profile-error'),
                );
              }
              final UserProfile profile =
                  (result as ResultSuccess<UserProfile>).value;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    profile.displayName,
                    key: const Key('member-profile-name'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '用户 ID：${profile.userId}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (profile.statusMessage != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text('状态：${profile.statusMessage}'),
                  ],
                  if (profile.bio != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(profile.bio!),
                  ],
                  const SizedBox(height: 8),
                  Text(
                    '资料版本：${profile.version}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              );
            },
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const Key('member-profile-close'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}
