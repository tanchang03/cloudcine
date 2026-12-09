import 'package:cloudcine/domain/services/version_compare.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('versionParts', () {
    test('剥掉 v 前缀、+build 与 -pre 后缀', () {
      expect(versionParts('v0.1.20'), [0, 1, 20]);
      expect(versionParts('0.1.20+120'), [0, 1, 20]);
      expect(versionParts('0.1.20-beta.1'), [0, 1, 20]);
      expect(versionParts('1.2.3.4'), [1, 2, 3, 4]);
    });

    test('读不懂的段按 0，不抛异常', () {
      expect(versionParts('x.y.z'), [0, 0, 0]);
      expect(versionParts(''), [0]);
    });
  });

  group('compareVersions', () {
    test('0.1.10 比 0.1.9 新（字符串比较会反过来）', () {
      expect(compareVersions('0.1.10', '0.1.9'), greaterThan(0));
      expect(compareVersions('0.1.9', '0.1.10'), lessThan(0));
      // 这条就是「别用字符串比大小」的回归证据。
      expect('0.1.10'.compareTo('0.1.9'), lessThan(0));
    });

    test('段数不同时短的补 0', () {
      expect(compareVersions('0.2', '0.2.0'), 0);
      expect(compareVersions('1.0', '1.0.1'), lessThan(0));
    });

    test('相等', () {
      expect(compareVersions('0.1.19', '0.1.19'), 0);
      expect(compareVersions('v0.1.19+119', '0.1.19'), 0);
    });
  });

  group('isNewerVersion', () {
    test('只认严格更新', () {
      expect(isNewerVersion('0.1.20', '0.1.19'), isTrue);
      expect(isNewerVersion('0.1.19', '0.1.19'), isFalse);
      expect(isNewerVersion('0.1.18', '0.1.19'), isFalse);
    });
  });
}
