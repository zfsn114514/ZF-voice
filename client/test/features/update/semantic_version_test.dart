import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/update/semantic_version.dart';

void main() {
  group('SemanticVersion', () {
    test('解析常规与 v 前缀版本，非法输入返回 null', () {
      expect(SemanticVersion.tryParse('1.2.3')?.toString(), '1.2.3');
      expect(SemanticVersion.tryParse('v0.1.0')?.toString(), '0.1.0');
      expect(SemanticVersion.tryParse(' 1.2.3-beta.2+5 ')?.toString(),
          '1.2.3-beta.2+5');
      expect(SemanticVersion.tryParse('1.2'), isNull);
      expect(SemanticVersion.tryParse('release-1'), isNull);
      expect(SemanticVersion.tryParse('1.2.3.4'), isNull);
    });

    test('按主次补丁比较，正式版高于同号预发布版', () {
      expect(compareVersions('1.2.3', '1.2.4'), lessThan(0));
      expect(compareVersions('1.10.0', '1.9.9'), greaterThan(0));
      expect(compareVersions('2.0.0', '1.99.99'), greaterThan(0));
      expect(compareVersions('1.0.0', '1.0.0'), 0);
      expect(compareVersions('1.0.0', '1.0.0-beta.1'), greaterThan(0));
      expect(compareVersions('1.0.0-beta.2', '1.0.0-beta.10'), lessThan(0));
      expect(compareVersions('1.0.0-alpha', '1.0.0-beta'), lessThan(0));
    });

    test('无法解析时比较结果为 null', () {
      expect(compareVersions('nightly', '1.0.0'), isNull);
    });

    test('相等判断忽略构建元数据', () {
      expect(
        SemanticVersion.tryParse('1.2.3+7'),
        SemanticVersion.tryParse('1.2.3+9'),
      );
    });
  });
}