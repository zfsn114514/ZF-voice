/// 语义化版本解析与比较（SemVer 2.0 的核心子集）。
///
/// 只处理发布标签常见形态：`1.2.3`、`v1.2.3`、`1.2.3-beta.2`、`1.2.3+5`。
/// 解析失败返回 null，由调用方决定如何提示，避免崩溃。
library;

/// 解析后的版本号：[major].[minor].[patch][-preRelease][+build]。
class SemanticVersion implements Comparable<SemanticVersion> {
  const SemanticVersion({
    required this.major,
    required this.minor,
    required this.patch,
    this.preRelease = const <String>[],
    this.build = '',
  });

  final int major;
  final int minor;
  final int patch;
  final List<String> preRelease;
  final String build;

  static final RegExp _pattern = RegExp(
    r'^[vV]?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+([0-9A-Za-z.-]+))?$',
  );

  /// 解析版本字符串；不符合 `x.y.z` 形态时返回 null。
  static SemanticVersion? tryParse(String raw) {
    final RegExpMatch? match = _pattern.firstMatch(raw.trim());
    if (match == null) {
      return null;
    }
    final int? major = int.tryParse(match.group(1)!);
    final int? minor = int.tryParse(match.group(2)!);
    final int? patch = int.tryParse(match.group(3)!);
    if (major == null || minor == null || patch == null) {
      return null;
    }
    final String? pre = match.group(4);
    return SemanticVersion(
      major: major,
      minor: minor,
      patch: patch,
      preRelease: pre == null || pre.isEmpty ? const <String>[] : pre.split('.'),
      build: match.group(5) ?? '',
    );
  }

  /// 是否带预发布标记（正式版高于同号预发布版）。
  bool get isPreRelease => preRelease.isNotEmpty;

  bool get isStable => !isPreRelease;

  @override
  int compareTo(SemanticVersion other) {
    if (major != other.major) {
      return major.compareTo(other.major);
    }
    if (minor != other.minor) {
      return minor.compareTo(other.minor);
    }
    if (patch != other.patch) {
      return patch.compareTo(other.patch);
    }
    // 无预发布标记的版本更高。
    if (preRelease.isEmpty && other.preRelease.isEmpty) {
      return 0;
    }
    if (preRelease.isEmpty) {
      return 1;
    }
    if (other.preRelease.isEmpty) {
      return -1;
    }
    final int shared =
        preRelease.length < other.preRelease.length
            ? preRelease.length
            : other.preRelease.length;
    for (int i = 0; i < shared; i++) {
      final String left = preRelease[i];
      final String right = other.preRelease[i];
      final int? leftNumber = int.tryParse(left);
      final int? rightNumber = int.tryParse(right);
      if (leftNumber != null && rightNumber != null) {
        if (leftNumber != rightNumber) {
          return leftNumber.compareTo(rightNumber);
        }
        continue;
      }
      // 数字标识符低于字母标识符。
      if (leftNumber != null) {
        return -1;
      }
      if (rightNumber != null) {
        return 1;
      }
      final int compare = left.compareTo(right);
      if (compare != 0) {
        return compare;
      }
    }
    return preRelease.length.compareTo(other.preRelease.length);
  }

  bool operator >(SemanticVersion other) => compareTo(other) > 0;

  bool operator <(SemanticVersion other) => compareTo(other) < 0;

  @override
  bool operator ==(Object other) =>
      other is SemanticVersion && compareTo(other) == 0;

  @override
  int get hashCode => Object.hash(major, minor, patch, preRelease.join('.'));

  @override
  String toString() {
    final String base = '$major.$minor.$patch';
    final String pre = preRelease.isEmpty ? '' : '-${preRelease.join('.')}';
    final String meta = build.isEmpty ? '' : '+$build';
    return '$base$pre$meta';
  }
}

/// 比较两个版本字符串；任一无法解析时返回 null。
int? compareVersions(String left, String right) {
  final SemanticVersion? a = SemanticVersion.tryParse(left);
  final SemanticVersion? b = SemanticVersion.tryParse(right);
  if (a == null || b == null) {
    return null;
  }
  return a.compareTo(b);
}