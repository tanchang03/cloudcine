/// 一次在线版本检查的结果（对应 CI 生成的 `latest.json`）。
///
/// ## 为什么是「清单文件」而不是直接读 GitHub API
///
/// 新版本的交付物以 **CI 构建产物**为准（`.github/workflows/release.yml`）。
/// Release job 在发布时顺手生成 `latest.json` 并作为 Release 资产上传，应用
/// 只请求一个稳定地址：
///
///     https://github.com/tanchang03/cloudcine/releases/latest/download/latest.json
///
/// 好处是：不占 GitHub API 的匿名额度、不用从文件名猜平台、以后要换镜像
/// （或加一个自建 CDN）只改清单地址，不用改三端代码。
///
/// ⛔ 清单里的版本号、包名、sha256 全部由 CI 从**实际产物**算出，
///    不是手写的。手写版本号正是 2026-10-11 那次「Release 标题 v0.1.6、
///    下载到的却是 0.1.1」事故的成因。
library;

/// 一个可下载的交付物。
class UpdateAsset {
  const UpdateAsset({
    required this.platform,
    required this.name,
    required this.url,
    this.sha256 = '',
    this.size = 0,
  });

  /// `macos` / `windows` / `android`。
  final String platform;

  /// 文件名，例如 `cloudcine-0.1.20-macos.dmg`。
  final String name;

  /// 直接下载地址（指向具体 tag，不随 latest 漂移）。
  final String url;

  /// 小写十六进制 sha256。空串表示清单没给（不校验，但会记日志）。
  final String sha256;

  /// 字节数。0 表示未知。
  final int size;

  /// 小写扩展名：`dmg` / `zip` / `msi` / `apk`。
  String get extension {
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return '';
    return name.substring(dot + 1).toLowerCase();
  }

  /// 各平台安装时优先选的包型。
  ///
  /// * macOS：`dmg` 优先 —— 里面带 Applications 软链，用户拖一下就装好；
  ///   zip 是兜底（解压后同样拖）。
  /// * Windows：`msi` 优先 —— 走 MajorUpgrade，能静默覆盖旧版；zip 只是
  ///   「解压即用」的兜底。
  /// * Android：只有一个通用 APK。
  static const Map<String, List<String>> preferredKinds = {
    'macos': ['dmg', 'zip'],
    'windows': ['msi', 'zip'],
    'android': ['apk'],
  };

  static UpdateAsset? fromJson(Map<String, Object?> json) {
    final platform = _str(json['platform']);
    final name = _str(json['name']);
    final url = _str(json['url']);
    if (platform.isEmpty || name.isEmpty || url.isEmpty) return null;
    return UpdateAsset(
      platform: platform,
      name: name,
      url: url,
      sha256: _str(json['sha256']).toLowerCase(),
      size: _int(json['size']) ?? 0,
    );
  }

  static String _str(Object? v) => v is String ? v.trim() : '';
  static int? _int(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }
}

/// 一次版本检查的完整结果。
class AppUpdate {
  const AppUpdate({
    required this.version,
    required this.tag,
    required this.assets,
    this.versionCode,
    this.notes = '',
    this.releaseUrl = '',
    this.publishedAt,
  });

  /// 纯版本号（`0.1.20`），用来与 [kAppVersion] 比大小。
  final String version;

  /// git tag（`v0.1.20`），只用于展示 / 拼链接。
  final String tag;

  /// Android versionCode（可选）。PC 端不用。
  final int? versionCode;

  /// 更新说明（Release 正文，CI 生成）。
  final String notes;

  /// Release 页面地址。
  final String releaseUrl;

  final DateTime? publishedAt;

  final List<UpdateAsset> assets;

  /// 从 `latest.json` 的 JSON 对象解析。
  ///
  /// 只强制要求 `version` 与非空 `assets`；其余字段缺失一律退默认值。
  /// 理由：清单是 CI 生成的、但用户可能从反代 / 缓存拿到一份旧版本 ——
  /// 「少一个字段」应该降级显示，而不是让整个升级入口报错。
  factory AppUpdate.fromJson(Map<String, Object?> json) {
    final version = _str(json['version']);
    if (version.isEmpty) {
      throw const FormatException('更新清单缺少 version');
    }
    final rawAssets = json['assets'];
    final assets = <UpdateAsset>[];
    if (rawAssets is List) {
      for (final item in rawAssets) {
        if (item is Map) {
          final a = UpdateAsset.fromJson(item.cast<String, Object?>());
          if (a != null) assets.add(a);
        }
      }
    }
    if (assets.isEmpty) {
      throw const FormatException('更新清单里没有任何可下载的交付物');
    }
    return AppUpdate(
      version: version,
      tag: _str(json['tag']).isEmpty ? 'v$version' : _str(json['tag']),
      versionCode: UpdateAsset._int(json['versionCode']),
      notes: _str(json['notes']),
      releaseUrl: _str(json['releaseUrl']),
      publishedAt: DateTime.tryParse(_str(json['publishedAt'])),
      assets: List.unmodifiable(assets),
    );
  }

  /// 某个平台的首选交付物。
  ///
  /// 按 [UpdateAsset.preferredKinds] 的顺序找；都找不到时退回该平台的第一个
  /// 资产（例如清单将来多了一种包型，旧客户端也不会「有更新但下不了」）。
  UpdateAsset? assetFor(String platform) {
    final preferred = UpdateAsset.preferredKinds[platform] ?? const [];
    for (final kind in preferred) {
      for (final a in assets) {
        if (a.platform == platform && a.extension == kind) return a;
      }
    }
    for (final a in assets) {
      if (a.platform == platform) return a;
    }
    return null;
  }

  /// 这个平台有没有可安装的包。
  bool supports(String platform) => assetFor(platform) != null;

  static String _str(Object? v) => v is String ? v.trim() : '';
}
