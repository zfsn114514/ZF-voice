/// 异步列表/详情控制器基类：统一管理
/// `loading / ready / empty / error / unauthorized / rateLimited` 状态。
library;

import 'package:flutter/foundation.dart';

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';
import 'package:zfvoice_client/state/app_session_controller.dart';
import 'package:zfvoice_client/state/view_status.dart';

abstract class AsyncController extends ChangeNotifier {
  AsyncController(this.session);

  final AppSessionController session;

  ViewStatus _status = ViewStatus.idle;
  ViewStatus get status => _status;

  AppError? _error;
  AppError? get error => _error;

  bool _actionBusy = false;

  /// 写操作（发送、创建、删除等）进行中。
  bool get actionBusy => _actionBusy;

  bool _disposed = false;

  String? get errorText => _error == null ? null : describeError(_error!);

  /// 进入列表/详情加载状态。
  void beginLoading() {
    _status = ViewStatus.loading;
    _error = null;
    _notify();
  }

  /// 进入写操作进行中状态（不清空已有数据）。
  void beginAction() {
    _actionBusy = true;
    _error = null;
    _notify();
  }

  void endAction() {
    _actionBusy = false;
    _notify();
  }

  /// 加载成功：`isEmpty` 决定 `ready` 与 `empty`。
  void applyLoaded({required bool isEmpty}) {
    _status = isEmpty ? ViewStatus.empty : ViewStatus.ready;
    _error = null;
    _notify();
  }

  /// 应用失败：会话失效时清空本地会话并标记 `unauthorized`。
  void applyFailure(AppError error) {
    _error = error;
    if (isSessionExpired(error)) {
      _status = ViewStatus.unauthorized;
      session.reportUnauthorized();
    } else if (error.code == ContractErrorCodes.rateLimited) {
      _status = ViewStatus.rateLimited;
    } else {
      _status = ViewStatus.error;
    }
    _notify();
  }

  /// 写操作失败：保留当前列表状态，仅记录错误。
  void applyActionFailure(AppError error) {
    _actionBusy = false;
    applyFailure(error);
  }

  /// 写操作失败但不改变列表/详情状态。
  ///
  /// 适用于“发送失败”“删除失败”这类局部失败：用户仍应看到已加载的列表，
  /// 错误以行内提示呈现，而不是整页错误态。会话失效仍会切到未授权。
  void applyActionError(AppError error) {
    _actionBusy = false;
    _error = error;
    if (isSessionExpired(error)) {
      _status = ViewStatus.unauthorized;
      session.reportUnauthorized();
    }
    _notify();
  }

  void reset() {
    _status = ViewStatus.idle;
    _error = null;
    _actionBusy = false;
    _notify();
  }

  void _notify() {
    if (_disposed) {
      return;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
