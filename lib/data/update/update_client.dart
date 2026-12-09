import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../../core/diagnostics/diag_log.dart';
import '../../domain/entities/app_update.dart';
import '../http/http_client.dart';

/// 更新清单地址。
///
/// 指向 Release 页的 `latest` 别名 —— 每次发版 CI 会把 `latest.json` 作为资产
/// 上传（见 `.github/workflows/release.yml` 的 release job），所以这个地址
/// **永远指向最新一版**，不需要客户端知道 tag。
///
/// 可以用 `--dart-define=CLOUDCINE_UPDATE_URL=...` 覆盖（内网镜像 / 测试用）。
const String kUpdateManifestUrl = String.fromEnvironment(
  'CLOUDCINE_UPDATE_URL',
  defaultValue:
      'https://github.com/tanchang03/cloudcine/releases/latest/download/latest.json',
);

/// 升级流程里所有可预期的失败。
///
/// 单独一个类型，是为了让 UI 把「网络不通 / 没有这个平台的包 / 校验失败」
/// 分成三句人话，而不是统一显示 `DioException [connection error]`。
class UpdateException implements Exception {
  const UpdateException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 拉清单 + 下载安装包。
class UpdateClient {
  UpdateClient({required HttpClientLike http, Dio? dio})
    : _http = http,
      _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              receiveTimeout: const Duration(minutes: 10),
              // 安装包是二进制，别让 dio 尝试当文本解析。
              responseType: ResponseType.bytes,
              validateStatus: (s) => s != null && s >= 200 && s < 300,
            ),
          );

  final HttpClientLike _http;
  final Dio _dio;

  /// 读取最新版本清单。
  Future<AppUpdate> fetchLatest() async {
    diag.info('升级', '检查更新：$kUpdateManifestUrl');
    final r = await _http.get(
      kUpdateManifestUrl,
      headers: const {
        'Accept': 'application/json',
        'Cache-Control': 'no-cache',
      },
      timeout: const Duration(seconds: 20),
    );

    if (r.isNetworkFailure) {
      throw UpdateException('连不上更新服务器（${r.rawBody}）');
    }
    if (r.statusCode == 404) {
      throw const UpdateException('还没有发布过任何版本');
    }
    if (!r.isSuccessStatus) {
      throw UpdateException('更新服务器返回 HTTP ${r.statusCode}');
    }
    final json = r.json;
    if (json == null) {
      throw const UpdateException('更新清单不是合法的 JSON');
    }
    try {
      final update = AppUpdate.fromJson(json);
      diag.info('升级', '最新版本 ${update.version}，交付物 ${update.assets.length} 个');
      return update;
    } on FormatException catch (e) {
      throw UpdateException('更新清单格式不对：${e.message}');
    }
  }

  /// 下载 [asset] 到 [dir]，返回落盘文件。
  ///
  /// 清单给了 sha256 就**必须**校验：CI 的产物从 GitHub 下载，中间可能被
  /// 代理 / 镜像换掉，装一个被改过的安装包比不升级严重得多。
  Future<File> download(
    UpdateAsset asset, {
    required Directory dir,
    void Function(int received, int total)? onProgress,
  }) async {
    // ⛔ 清单来自网络，文件名不能直接拼进路径：`../../x` 会写到临时目录之外。
    //    只认 basename，且必须与原串一致。
    final fileName = p.basename(asset.name);
    if (fileName.isEmpty || fileName != asset.name) {
      throw const UpdateException('安装包文件名不合法');
    }
    final uri = Uri.tryParse(asset.url);
    if (uri == null || uri.scheme != 'https') {
      throw const UpdateException('安装包地址不是 https，拒绝下载');
    }

    await dir.create(recursive: true);
    final target = File(p.join(dir.path, fileName));
    if (await target.exists()) {
      // 上次中断留下的半截文件不能直接复用；先删，省得 sha256 校验每次都失败。
      await target.delete();
    }

    diag.info('升级', '下载 ${asset.name}（${asset.size} B）→ ${target.path}');
    try {
      await _dio.download(
        asset.url,
        target.path,
        onReceiveProgress: onProgress,
        deleteOnError: true,
        options: Options(
          receiveTimeout: const Duration(minutes: 10),
          followRedirects: true,
        ),
      );
    } on DioException catch (e) {
      throw UpdateException('下载失败：${e.type.name}：${e.message}');
    }

    final size = await target.length();
    if (asset.size > 0 && size != asset.size) {
      await target.delete();
      throw UpdateException('下载不完整：应为 ${asset.size} 字节，实际 $size 字节');
    }

    if (asset.sha256.isNotEmpty) {
      final actual = await _sha256Of(target);
      if (actual != asset.sha256.toLowerCase()) {
        await target.delete();
        throw const UpdateException('安装包校验失败（sha256 不匹配），已删除');
      }
    } else {
      diag.warn('升级', '清单没有给 sha256，跳过校验：${asset.name}');
    }

    diag.info('升级', '下载完成：${asset.name}（$size B）');
    return target;
  }

  static Future<String> _sha256Of(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  /// 释放下载用的连接池。
  void dispose() => _dio.close(force: true);
}
