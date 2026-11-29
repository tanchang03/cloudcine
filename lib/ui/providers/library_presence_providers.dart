import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/diagnostics/diag_log.dart';
import '../../core/error/drive_error.dart';
import '../../domain/entities/drive_provider.dart';
import '../../domain/services/library_presence.dart';
import 'app_providers.dart';
import 'library_providers.dart';
import 'scan_providers.dart';

/// 「检查失效文件」的界面状态。
class LibraryPresenceState {
  const LibraryPresenceState({
    this.running = false,
    this.removing = false,
    this.progress,
    this.outcome,
    this.error,
    this.removed = 0,
  });

  /// 正在打网盘检查。
  final bool running;

  /// 正在把失效条目从库里删掉（本地写库，通常几百毫秒）。
  final bool removing;

  /// 检查中的实时进度。仅 [running] 为真时有值。
  final PresenceCheckProgress? progress;

  /// 上一次检查的结果。
  final PresenceCheckOutcome? outcome;

  /// 上一次检查的失败原因（面向用户）。
  final String? error;

  /// 上一次「移除失效条目」真正从库里删掉的行数。
  ///
  /// 与 `outcome.missing.length` 不一定相等：用户可能在检查之后、点确认之前
  /// 又从别的入口删过几条。界面报「已移除 N 个」时要用这个数字。
  final int removed;

  bool get hasRun => outcome != null || error != null;

  bool get busy => running || removing;

  @override
  String toString() => 'LibraryPresenceState(running=$running, '
      'removing=$removing, error=${error ?? "-"})';
}

/// 「检查媒体库里的文件是否还在网盘上」的控制器。
///
/// ## 它不删任何网盘文件
///
/// 这条路径的方向与「批量删除」**相反**：那边是用户要删网盘上的东西，
/// 这边是网盘上已经没有了、要把本地索引清掉。所以全程只有读请求
/// （列目录 + 取链确认），用户按下「移除」时删的也只是本地库里的行 ——
/// 界面上必须把这件事说清楚，否则用户会以为自己在删网盘文件。
///
/// ## 为什么复用 `MissingMediaController.removeMany`
///
/// 那条路径已经处理好了「删文件 + 清字幕引用 / 续播点 / 播放偏好 +
/// 重算作品计数 + 名下一条不剩时删作品行 + 作废八个 provider」。
/// 这里另写一份的话，两处口径迟早漂移 —— 而漂移的表现是「从播放器里移除
/// 干净了，从检查页移除却留下一张空卡片」。
class LibraryPresenceController extends Notifier<LibraryPresenceState> {
  PresenceCheckCancellation? _cancel;
  bool _disposed = false;

  @override
  LibraryPresenceState build() {
    _disposed = false;
    ref.onDispose(() => _disposed = true);
    return const LibraryPresenceState();
  }

  /// 请求停止检查（在请求边界生效）。
  void cancel() => _cancel?.cancel();

  /// 开始检查 [provider] 这一家网盘。
  ///
  /// ⛔ 扫描在跑时不发起：两边的节流器是各自实例，并发跑等于把实际 QPS
  /// 翻倍 —— 而夸克那条约 3 QPS 的安全线是实测出来的。
  Future<void> start({required DriveProvider provider}) async {
    if (state.busy) return;

    if (ref.read(scanControllerProvider).running) {
      _emit(
        const LibraryPresenceState(
          error: '正在扫描媒体库，等扫描结束后再检查'
              '（两边同时跑会把网盘的限流线顶穿）。',
        ),
      );
      return;
    }

    final token = PresenceCheckCancellation();
    _cancel = token;
    _emit(const LibraryPresenceState(running: true));

    try {
      final checker = LibraryPresenceChecker(
        registry: ref.read(adapterRegistryProvider),
        library: ref.read(mediaRepositoryProvider),
        policy: await buildScanPolicy(ref),
      );
      final outcome = await checker.check(
        provider,
        cancel: token,
        onProgress: (p) => _emit(
          LibraryPresenceState(running: true, progress: p),
        ),
      );
      _emit(LibraryPresenceState(outcome: outcome));
    } on DriveException catch (e) {
      _emit(LibraryPresenceState(error: _explain(e)));
    } catch (e) {
      diag.error('检查', '检查失效文件失败：$e');
      _emit(LibraryPresenceState(error: '检查失败：$e'));
    } finally {
      _cancel = null;
    }
  }

  /// 把 [PresenceCheckOutcome.missing] 里那些条目从媒体库里移除。
  ///
  /// 返回真正删掉的行数。没有可删的（还没检查 / 已删过）时返回 0，
  /// 调用方据此决定要不要弹提示。
  Future<int> removeMissing() async {
    final outcome = state.outcome;
    if (outcome == null || outcome.missing.isEmpty || state.busy) return 0;

    _emit(LibraryPresenceState(outcome: outcome, removing: true));
    final removed = await ref
        .read(missingMediaControllerProvider)
        .removeMany(outcome.missing);
    diag.info('检查', '从媒体库移除失效条目：$removed 个'
        '（清单 ${outcome.missing.length} 个）');

    _emit(
      LibraryPresenceState(
        outcome: outcome.copyWith(missing: const []),
        removed: removed,
      ),
    );
    return removed;
  }

  void _emit(LibraryPresenceState next) {
    if (_disposed) return;
    state = next;
  }

  static String _explain(DriveException e) => switch (e.type) {
        DriveErrorType.unauthorized => '登录已失效，请重新扫码登录后再检查。',
        DriveErrorType.network => '网络不可用，请检查网络连接后再检查。',
        DriveErrorType.rateLimited => '请求过于频繁，被网盘限流了，请稍后再试。',
        DriveErrorType.unsupported => e.message,
        _ => '检查失败：${e.message}',
      };
}

final libraryPresenceControllerProvider =
    NotifierProvider<LibraryPresenceController, LibraryPresenceState>(
  LibraryPresenceController.new,
);
