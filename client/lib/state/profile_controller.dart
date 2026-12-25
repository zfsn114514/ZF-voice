/// 个人资料控制器：`If-Match` 版本乐观并发，412 冲突时提示并刷新。
library;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/control_plane.dart';
import 'package:zfvoice_client/state/async_controller.dart';

class ProfileController extends AsyncController {
  ProfileController(super.session);

  UserProfile? _profile;
  UserProfile? get profile => _profile;

  bool _conflict = false;

  /// 最近一次更新遇到 `precondition_failed`（412）：界面应提示并展示刷新后的版本。
  bool get conflict => _conflict;

  Future<void> load() async {
    beginLoading();
    final Result<UserProfile> result = await session.client.profile.getMine();
    result.when(
      success: (UserProfile value) {
        _profile = value;
        applyLoaded(isEmpty: false);
      },
      failure: applyFailure,
    );
  }

  /// 更新资料（携带当前版本号）；冲突时返回 false、置 [conflict] 并重新拉取。
  Future<bool> update({
    String? displayName,
    String? avatarUrl,
    String? bio,
    String? statusMessage,
  }) async {
    final UserProfile? current = _profile;
    if (current == null) {
      return false;
    }
    beginAction();
    final String? trimmedAvatar = avatarUrl?.trim();
    final Result<UserProfile> result = await session.client.profile.updateMine(
      UpdateProfileRequest(
        expectedVersion: current.version,
        displayName: displayName == null || displayName.isEmpty ? null : displayName,
        avatarUrl: avatarUrl == null
            ? null
            : Present<String?>(
                trimmedAvatar == null || trimmedAvatar.isEmpty
                    ? null
                    : trimmedAvatar,
              ),
        bio: bio,
        statusMessage: statusMessage,
      ),
    );
    bool ok = false;
    bool conflict = false;
    result.when(
      success: (UserProfile value) {
        _profile = value;
        ok = true;
        endAction();
      },
      failure: (AppError error) {
        conflict = _isConflict(error);
        applyActionFailure(error);
      },
    );
    _conflict = conflict;
    if (conflict) {
      await load();
    } else {
      notifyListeners();
    }
    return ok;
  }

  static bool _isConflict(AppError error) {
    return error is ApiFailure &&
        (error.code == ContractErrorCodes.preconditionFailed ||
            error.statusCode == 412);
  }
}
