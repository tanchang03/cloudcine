import 'package:cloudcine/domain/entities/app_update.dart';
import 'package:flutter_test/flutter_test.dart';

/// CI 生成的 `latest.json` 形状。
///
/// 这个 fixture 刻意写成「三个平台齐全」的完整形态：解析器一旦把某个平台的
/// 资产漏掉，测试会直接红，而不是等到用户点「下载并安装」才报「没有安装包」。
Map<String, Object?> _manifest() => {
  'schema': 1,
  'version': '0.1.20',
  'versionCode': 120,
  'tag': 'v0.1.20',
  'publishedAt': '2026-12-09T12:00:00Z',
  'releaseUrl': 'https://github.com/tanchang03/cloudcine/releases/tag/v0.1.20',
  'notes': '## 更新内容\n- 修了一个问题',
  'assets': [
    {
      'platform': 'macos',
      'name': 'cloudcine-0.1.20-macos.zip',
      'url': 'https://example.com/cloudcine-0.1.20-macos.zip',
      'sha256': List.filled(32, 'AA').join(),
      'size': 100,
    },
    {
      'platform': 'macos',
      'name': 'cloudcine-0.1.20-macos.dmg',
      'url': 'https://example.com/cloudcine-0.1.20-macos.dmg',
      'sha256': List.filled(32, 'bb').join(),
      'size': 200,
    },
    {
      'platform': 'windows',
      'name': 'cloudcine-0.1.20-windows-x64.zip',
      'url': 'https://example.com/cloudcine-0.1.20-windows-x64.zip',
      'size': 300,
    },
    {
      'platform': 'windows',
      'name': 'cloudcine-0.1.20-windows-x64.msi',
      'url': 'https://example.com/cloudcine-0.1.20-windows-x64.msi',
      'size': 400,
    },
    {
      'platform': 'android',
      'name': 'cloudcine-0.1.20-b120-android.apk',
      'url': 'https://example.com/cloudcine-0.1.20-b120-android.apk',
      'size': 500,
    },
  ],
};

void main() {
  group('AppUpdate.fromJson', () {
    test('完整清单全部字段都读出来', () {
      final u = AppUpdate.fromJson(_manifest());
      expect(u.version, '0.1.20');
      expect(u.tag, 'v0.1.20');
      expect(u.versionCode, 120);
      expect(u.releaseUrl, contains('/releases/tag/v0.1.20'));
      expect(u.notes, contains('修了一个问题'));
      expect(u.publishedAt, isNotNull);
      expect(u.assets, hasLength(5));
    });

    test('sha256 统一转小写，方便与下载后算出的值直接比', () {
      final u = AppUpdate.fromJson(_manifest());
      final dmg = u.assetFor('macos')!;
      expect(dmg.sha256, List.filled(32, 'bb').join());
    });

    test('缺 notes / releaseUrl 退默认值，不报错', () {
      final json =
          _manifest()
            ..remove('notes')
            ..remove('releaseUrl')
            ..remove('publishedAt');
      final u = AppUpdate.fromJson(json);
      expect(u.notes, '');
      expect(u.releaseUrl, '');
      expect(u.publishedAt, isNull);
    });

    test('缺 version 直接抛（否则会拿空串去比大小）', () {
      final json = _manifest()..remove('version');
      expect(() => AppUpdate.fromJson(json), throwsFormatException);
    });

    test('没有资产直接抛（有更新但下不了，等于假更新）', () {
      final json = _manifest()..['assets'] = <Object?>[];
      expect(() => AppUpdate.fromJson(json), throwsFormatException);
    });

    test('坏掉的资产项被跳过，好的仍然保留', () {
      final json = _manifest();
      (json['assets'] as List).insert(0, {
        'platform': 'macos',
        'name': 'x.dmg',
      });
      final u = AppUpdate.fromJson(json);
      expect(u.assets, hasLength(5));
    });
  });

  group('assetFor', () {
    test('macOS 优先 dmg，而不是 zip', () {
      final u = AppUpdate.fromJson(_manifest());
      expect(u.assetFor('macos')!.extension, 'dmg');
    });

    test('Windows 优先 msi，而不是 zip', () {
      final u = AppUpdate.fromJson(_manifest());
      expect(u.assetFor('windows')!.extension, 'msi');
    });

    test('Android 只有 apk', () {
      final u = AppUpdate.fromJson(_manifest());
      expect(u.assetFor('android')!.extension, 'apk');
    });

    test('没有该平台时返回 null', () {
      final u = AppUpdate.fromJson(_manifest());
      expect(u.assetFor('linux'), isNull);
      expect(u.supports('linux'), isFalse);
    });

    test('没有首选包型时退回该平台第一个资产', () {
      final json = _manifest();
      json['assets'] = [
        {
          'platform': 'windows',
          'name': 'cloudcine-0.1.20-windows-x64.msix',
          'url': 'https://example.com/x.msix',
        },
      ];
      final u = AppUpdate.fromJson(json);
      expect(u.assetFor('windows')!.name, endsWith('.msix'));
    });
  });
}
