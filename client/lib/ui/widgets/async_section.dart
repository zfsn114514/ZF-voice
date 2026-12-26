/// 统一的异步状态展示组件：加载中 / 空态 / 错误态 / 内容。
library;

import 'package:flutter/material.dart';

import 'package:zfvoice_client/state/view_status.dart';

class AsyncSection extends StatelessWidget {
  const AsyncSection({
    super.key,
    required this.status,
    required this.errorText,
    required this.onRetry,
    required this.emptyText,
    required this.child,
    this.emptyChild,
  });

  final ViewStatus status;
  final String? errorText;
  final VoidCallback onRetry;
  final String emptyText;
  final Widget child;

  /// 空态可选自定义内容（为空时仅展示 [emptyText]）。
  final Widget? emptyChild;

  @override
  Widget build(BuildContext context) {
    switch (status) {
      case ViewStatus.idle:
      case ViewStatus.ready:
        return child;
      case ViewStatus.loading:
        return const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: CircularProgressIndicator(),
          ),
        );
      case ViewStatus.empty:
        if (emptyChild != null) {
          return Center(child: emptyChild);
        }
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(emptyText, textAlign: TextAlign.center),
          ),
        );
      case ViewStatus.error:
      case ViewStatus.rateLimited:
      case ViewStatus.unauthorized:
        return ErrorPanel(
          message: status == ViewStatus.unauthorized
              ? '登录已失效，请重新登录'
              : (errorText ?? '请求失败'),
          detail: status == ViewStatus.unauthorized ? errorText : null,
          onRetry: onRetry,
        );
    }
  }
}

class ErrorPanel extends StatelessWidget {
  const ErrorPanel({
    super.key,
    required this.message,
    this.detail,
    this.onRetry,
  });

  final String message;
  final String? detail;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.error_outline, color: colors.error),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      message,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                ],
              ),
              if (detail != null) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  detail!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                ),
              ],
              if (onRetry != null) ...<Widget>[
                const SizedBox(height: 16),
                FilledButton.tonal(
                  onPressed: onRetry,
                  child: const Text('重试'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
