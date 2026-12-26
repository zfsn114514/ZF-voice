/// 更新检查：从 GitHub Releases 读取最新版本并给出兼容性判断。
///
/// 只做“检查与提示”：下载与安装交给系统浏览器/包管理器，客户端不落盘可执行
/// 文件，避免在没有签名与回滚机制时自动替换正在运行的程序。
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'package:zfvoice_client/core/app_info.dart';
import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/core/result.dart';
import 'package:zfvoice_client/features/control_plane/api_transport.dart';
import 'package:zfvoice_client/features/update/semantic_version.dart';
import 'package:zfvoice_client/state/view_status.dart' show describeError;

/// 发布包里的单个资产（安装包或校验文件）。
class UpdateAsset {
  const UpdateAsset({
    required this.name,
    required this.downloadUrl,
    required this.sizeBytes,
    this.digest,
  });

  final String name;
  final String downloadUrl;
  final int sizeBytes;

  /// GitHub 提供的 `sha256:...` 摘要；旧发布可能为空。
  final String? digest;

  String? get sha256 {
    final String? value = digest;
    if (value == null) {
      return null;
    }
    final int index = value.indexOf(':');
    return index < 0 ? value : value.substring(index + 1);
  }
}

/// 更新检查结果。
class UpdateCheckResult {
  const UpdateCheckResult({
    required this.currentVersion,
    required this.latestVersion,
    required this.releaseUrl,
    required this.releaseNotes,
    required this.publishedAt,
    required this.assets,
    required this.compatible,
    required this.assetHint,
  });

  final String currentVersion;
  final String latestVersion;
  final String releaseUrl;
  final String releaseNotes;
  final DateTime? publishedAt;
  final List<UpdateAsset> assets;

  /// 主版本一致即可平滑升级；主版本不同需按迁移说明处理。
  final bool compatible;

  /// 面向当前平台的首选安装包（找不到时为 null）。
  final UpdateAsset? assetHint;

  bool get hasUpdate {
    final int? compare = compareVersions(latestVersion, currentVersion);
    return compare != null && compare > 0;
  }
}

/// GitHub Releases 更新检查器；界面通过监听器刷新状态。
class UpdateChecker extends ChangeNotifier {
  UpdateChecker({
    required ApiTransport transport,
    String repository = kUpdateRepository,
    String currentVersion = kAppVersion,
    String? platformHint,
  })  : _transport = transport,
        _repository = repository,
        _currentVersion = currentVersion,
        _platformHint = platformHint;

  static const String _apiHost = 'https://api.github.com';

  final ApiTransport _transport;
  final String _repository;
  final String _currentVersion;
  final String? _platformHint;

  String get currentVersion => _currentVersion;

  bool _checking = false;
  bool get checking => _checking;

  String? _errorText;
  String? get errorText => _errorText;

  UpdateCheckResult? _result;
  UpdateCheckResult? get result => _result;

  DateTime? _checkedAt;
  DateTime? get checkedAt => _checkedAt;

  /// 检查最新发布；成功返回结果（无更新时 `hasUpdate=false`），失败返回 null。
  Future<UpdateCheckResult?> check() async {
    if (_checking) {
      return _result;
    }
    _checking = true;
    _errorText = null;
    notifyListeners();

    final Result<UpdateCheckResult> result = await _fetch();
    _checking = false;
    _checkedAt = DateTime.now();
    return result.when(
      success: (UpdateCheckResult value) {
        _result = value;
        _errorText = null;
        notifyListeners();
        return value;
      },
      failure: (AppError error) {
        _errorText = describeError(error);
        notifyListeners();
        return null;
      },
    );
  }

  Future<Result<UpdateCheckResult>> _fetch() async {
    final Uri uri =
        Uri.parse('$_apiHost/repos/$_repository/releases/latest');
    final ApiHttpResponse response;
    try {
      response = await _transport.send(ApiHttpRequest(
        method: 'GET',
        uri: uri,
        headers: const <String, String>{
          'accept': 'application/vnd.github+json',
          'x-github-api-version': '2022-11-28',
        },
        timeout: const Duration(seconds: 15),
      ));
    } catch (error) {
      return ResultFailure<UpdateCheckResult>(
        _failure('更新服务不可用，请检查网络后重试', error),
      );
    }
    if (response.statusCode == 404) {
      return const ResultFailure<UpdateCheckResult>(
        UpdateFailure('仓库暂无发布版本'),
      );
    }
    if (response.statusCode != 200) {
      return ResultFailure<UpdateCheckResult>(
        UpdateFailure('更新服务返回 ${response.statusCode}'),
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      return const ResultFailure<UpdateCheckResult>(
        UpdateFailure('更新服务返回了无法解析的内容'),
      );
    }
    if (decoded is! Map<String, Object?>) {
      return const ResultFailure<UpdateCheckResult>(
        UpdateFailure('更新服务返回了意外的数据结构'),
      );
    }
    final String? tag = decoded['tag_name'] as String?;
    final String? releaseUrl = decoded['html_url'] as String?;
    if (tag == null || tag.trim().isEmpty) {
      return const ResultFailure<UpdateCheckResult>(
        UpdateFailure('发布信息缺少版本号'),
      );
    }
    final SemanticVersion? latest = SemanticVersion.tryParse(tag);
    final SemanticVersion? current = SemanticVersion.tryParse(_currentVersion);
    if (latest == null || current == null) {
      return const ResultFailure<UpdateCheckResult>(
        UpdateFailure('版本号格式不受支持'),
      );
    }
    final List<UpdateAsset> assets = <UpdateAsset>[];
    final Object? rawAssets = decoded['assets'];
    if (rawAssets is List<Object?>) {
      for (final Object? item in rawAssets) {
        if (item is! Map<String, Object?>) {
          continue;
        }
        final String? name = item['name'] as String?;
        final String? url = item['browser_download_url'] as String?;
        if (name == null || url == null) {
          continue;
        }
        final Object? size = item['size'];
        assets.add(UpdateAsset(
          name: name,
          downloadUrl: url,
          sizeBytes: size is int ? size : 0,
          digest: item['digest'] as String?,
        ));
      }
    }
    final String notes = (decoded['body'] as String?) ?? '';
    final String? published = decoded['published_at'] as String?;
    return ResultSuccess<UpdateCheckResult>(UpdateCheckResult(
      currentVersion: current.toString(),
      latestVersion: latest.toString(),
      releaseUrl: releaseUrl ?? 'https://github.com/$_repository/releases',
      releaseNotes: notes,
      publishedAt: published == null ? null : DateTime.tryParse(published),
      assets: List<UpdateAsset>.unmodifiable(assets),
      compatible: latest.major == current.major,
      assetHint: _pickAsset(assets),
    ));
  }

  /// 按平台关键字挑选安装包：优先与当前平台匹配，其次不限平台。
  UpdateAsset? _pickAsset(List<UpdateAsset> assets) {
    final String hint = (_platformHint ?? _defaultPlatformHint()).toLowerCase();
    for (final UpdateAsset asset in assets) {
      final String name = asset.name.toLowerCase();
      if (name.contains(hint) && _isInstallable(name)) {
        return asset;
      }
    }
    for (final UpdateAsset asset in assets) {
      if (_isInstallable(asset.name.toLowerCase())) {
        return asset;
      }
    }
    return null;
  }

  bool _isInstallable(String name) =>
      name.endsWith('.exe') ||
      name.endsWith('.msi') ||
      name.endsWith('.apk') ||
      name.endsWith('.zip');

  String _defaultPlatformHint() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return 'android';
    }
    if (defaultTargetPlatform == TargetPlatform.windows) {
      return 'windows';
    }
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      return 'macos';
    }
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return 'ios';
    }
    return 'linux';
  }

  UpdateFailure _failure(String message, Object error) =>
      UpdateFailure(redactSensitive('$message（${error.runtimeType}）'));

}

/// 更新检查失败（已脱敏，可安全展示）。
class UpdateFailure extends AppError {
  const UpdateFailure(String message) : super(code: 'update_unavailable', message: message);
}