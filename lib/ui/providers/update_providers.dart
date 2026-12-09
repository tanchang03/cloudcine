import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/app_version.dart';
import '../../core/diagnostics/diag_log.dart';
import '../../data/db/settings_store.dart';
import '../../data/update/update_client.dart';
import '../../data/update/update_installer.dart';
import '../../domain/entities/app_update.dart';
import '../../domain/services/version_compare.dart';
import 'app_providers.dart';

/// 升级流程的阶段。
enum UpdatePhase {
  /// 还没查过。
  idle,

  /// 正在请求 `latest.json`。
  checking,

  /// 已经是最新版。
  upToDate,

  /// 发现新版，等用户决定。
  available,

  /// 正在下载安装包。
  downloading,

  /// 下载完成，安装包已交给系统。
  ready,

  /// 出错了（网络 / 清单 / 校验 / 安装）。
  error,
}

/// 设置页「关于」里那一块升级区的状态。
class UpdateUiState {
  const UpdateUiState({
    this.phase = UpdatePhase.idle,
    this.update,
    this.progress,
    this.message = '',
  });

  final UpdatePhase phase;

  /// 发现的新版本（[UpdatePhase.available] 之后非空）。
  final AppUpdate? update;

  /// 下载进度 0..1。`null` 表示服务器没给总长度。
  final double? progress;

  /// 一句话说明（成功 / 失败 / 安装指引）。
  final String message;

  bool get busy =>
      phase == UpdatePhase.checking || phase == UpdatePhase.downloading;

  bool get hasUpdate =>
      update != null && isNewerVersion(update!.version, kAppVersion);
}

/// 当前平台在清单里的 id。
String currentUpdatePlatform() {
  if (Platform.isMacOS) return 'macos';
  if (Platform.isWindows) return 'windows';
  if (Platform.isAndroid) return 'android';
  return Platform.operatingSystem;
}

final updateClientProvider = Provider<UpdateClient>((ref) {
  final client = UpdateClient(http: ref.watch(httpClientProvider));
  ref.onDispose(client.dispose);
  return client;
});

final updateInstallerProvider = Provider<UpdateInstaller>(
  (ref) => const PlatformUpdateInstaller(),
);

/// 升级流程的唯一状态机。
class UpdateController extends Notifier<UpdateUiState> {
  @override
  UpdateUiState build() => const UpdateUiState();

  /// 检查更新。
  ///
  /// [silent] 为 true 时用于启动后的后台检查：失败不打扰用户，且用户
  /// 「跳过此版本」的版本不再提示。
  Future<void> check({bool silent = false, String? skippedVersion}) async {
    if (state.busy) return;
    state = const UpdateUiState(phase: UpdatePhase.checking);

    try {
      final latest = await ref.read(updateClientProvider).fetchLatest();
      final store = ref.read(settingsStoreProvider);
      // 只记**成功**：断网时也写时间的话，用户一次断网启动就会让接下来
      // 24 小时都不再检查。
      await store.writeDateTime(SettingKeys.updateLastCheckAt, DateTime.now());

      if (!isNewerVersion(latest.version, kAppVersion)) {
        diag.info('升级', '已是最新版（$kAppVersion）');
        state = const UpdateUiState(phase: UpdatePhase.upToDate);
        return;
      }

      if (silent &&
          skippedVersion != null &&
          latest.version == skippedVersion) {
        diag.info('升级', '静默检查发现 ${latest.version}，但用户已跳过');
        state = const UpdateUiState();
        return;
      }

      diag.info('升级', '发现新版本 ${latest.version}（当前 $kAppVersion）');
      state = UpdateUiState(phase: UpdatePhase.available, update: latest);
    } catch (e) {
      diag.warn('升级', '检查更新失败：$e');
      if (silent) {
        // 启动时的静默检查失败**不弹任何东西** —— 用户没主动问，别拿网络
        // 问题打断他看片。诊断日志里留一条即可。
        state = const UpdateUiState();
        return;
      }
      state = UpdateUiState(
        phase: UpdatePhase.error,
        message: e is UpdateException ? e.message : '$e',
      );
    }
  }

  /// 下载并交给系统安装。
  Future<void> downloadAndInstall() async {
    final update = state.update;
    if (update == null || state.busy) return;

    final platform = currentUpdatePlatform();
    final asset = update.assetFor(platform);
    if (asset == null) {
      state = UpdateUiState(
        phase: UpdatePhase.error,
        update: update,
        message:
            '这个版本没有 ${_platformLabel(platform)} 的安装包，'
            '请到 Release 页手动下载。',
      );
      return;
    }

    state = UpdateUiState(
      phase: UpdatePhase.downloading,
      update: update,
      progress: 0,
      message: '正在下载 ${asset.name}…',
    );

    try {
      final tmp = await getTemporaryDirectory();
      final dir = Directory(
        '${tmp.path}${Platform.pathSeparator}cloudcine-update',
      );
      final file = await ref
          .read(updateClientProvider)
          .download(
            asset,
            dir: dir,
            onProgress: (received, total) {
              if (state.phase != UpdatePhase.downloading) return;
              state = UpdateUiState(
                phase: UpdatePhase.downloading,
                update: update,
                progress: total > 0 ? received / total : null,
                message: '正在下载 ${asset.name}…',
              );
            },
          );

      final outcome = await ref
          .read(updateInstallerProvider)
          .install(update, asset, file);

      state = UpdateUiState(
        phase: UpdatePhase.ready,
        update: update,
        progress: 1,
        message: outcome.message,
      );

      if (outcome.requiresExit) {
        // 给 UI 一帧时间把「正在安装…」画出来，然后退出让 MSI 覆盖文件。
        await Future<void>.delayed(const Duration(milliseconds: 700));
        exit(0);
      }
    } catch (e) {
      diag.error('升级', '下载 / 安装失败', error: e);
      state = UpdateUiState(
        phase: UpdatePhase.error,
        update: update,
        message: e is UpdateException ? e.message : '$e',
      );
    }
  }

  /// 「跳过此版本」：只静默检查不再提示这个版本。
  Future<void> skipCurrent() async {
    final update = state.update;
    if (update == null) return;
    await ref
        .read(settingsStoreProvider)
        .write(SettingKeys.updateSkippedVersion, update.version);
    diag.info('升级', '已跳过 ${update.version}');
    state = const UpdateUiState();
  }

  /// 清掉错误 / 已是最新提示，回到初始态。
  void reset() => state = const UpdateUiState();

  static String _platformLabel(String platform) => switch (platform) {
    'macos' => 'macOS',
    'windows' => 'Windows',
    'android' => 'Android',
    _ => platform,
  };
}

final updateControllerProvider =
    NotifierProvider<UpdateController, UpdateUiState>(UpdateController.new);

/// 启动后的**静默**检查（纯副作用 Provider）。
///
/// 延迟 8 秒：让媒体库首屏先出来。升级检查要联网，不该跟首屏抢带宽。
/// 24 小时内只查一次（`update_last_check_at`），失败不打扰用户。
///
/// ⛔ 与 `progressSyncSchedulerProvider` 同一条规矩：**它不产出值，必须有人
///    watch 才生效**（在 `CloudCineApp.build` 里）。漏了的话表现是「启动时
///    永远不检查更新」，而且没有任何报错。
final updateAutoCheckProvider = Provider<void>((ref) {
  Timer? timer;
  var disposed = false;

  timer = Timer(const Duration(seconds: 8), () async {
    if (disposed) return;
    try {
      final store = ref.read(settingsStoreProvider);
      final last = await store.readDateTime(SettingKeys.updateLastCheckAt);
      if (last != null &&
          DateTime.now().difference(last) < const Duration(hours: 24)) {
        return;
      }
      // 用户可能已经手动查过一次，别用静默结果覆盖他正在看的界面。
      if (ref.read(updateControllerProvider).phase != UpdatePhase.idle) return;
      final skipped = await store.read(SettingKeys.updateSkippedVersion);
      await ref
          .read(updateControllerProvider.notifier)
          .check(silent: true, skippedVersion: skipped);
    } catch (e) {
      diag.debug('升级', '静默检查跳过：$e');
    }
  });

  ref.onDispose(() {
    disposed = true;
    timer?.cancel();
  });
});
