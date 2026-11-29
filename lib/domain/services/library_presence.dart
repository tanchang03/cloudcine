import '../../core/diagnostics/diag_log.dart';
import '../../core/error/drive_error.dart';
import '../adapters/cloud_drive_adapter.dart';
import '../adapters/media_repository.dart';
import '../entities/drive_provider.dart';
import '../entities/media_item.dart';
import '../entities/scan_policy.dart';
import 'missing_media.dart';
import 'request_throttle.dart';

/// 检查「媒体库里的文件是不是还在网盘上」的取消信号。
///
/// 与 `ScanCancellation` 同一个形状（协作式、在请求边界生效）：一次检查要打
/// 几百上千次网盘请求，用户按「停止」之后必须能在一两秒内真的停下来，
/// 而不是等整轮跑完。
class PresenceCheckCancellation {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;
}

/// 检查进度（推给界面）。
class PresenceCheckProgress {
  const PresenceCheckProgress({
    required this.listedDirs,
    required this.totalDirs,
    required this.checkedFiles,
    required this.totalFiles,
    required this.missingFiles,
    this.currentPath,
    this.confirming = false,
  });

  /// 已经列过的目录数。
  final int listedDirs;

  /// 这次要列的目录总数（按库里文件的 `dirId` 去重后）。
  final int totalDirs;

  /// 已经有结论的文件数（列目录时算「在」的 + 逐个确认过的）。
  final int checkedFiles;

  /// 库里这家网盘的文件总数。
  final int totalFiles;

  /// 目前**确认已经不在网盘上**的文件数。
  final int missingFiles;

  /// 正在看的目录（展示用）。
  final String? currentPath;

  /// 是否进入了第二阶段（逐个确认候选文件）。
  ///
  /// 界面要能区分这两段：第一阶段是「列目录」，几百个目录要跑几分钟；
  /// 第二阶段通常只有几个文件，但每个都是一次独立请求。不说清楚的话，
  /// 用户会以为进度条卡在 100% 不动了。
  final bool confirming;

  @override
  String toString() => 'PresenceCheckProgress(目录 $listedDirs/$totalDirs, '
      '文件 $checkedFiles/$totalFiles, 失效 $missingFiles, '
      '确认阶段=$confirming)';
}

/// 一次检查的结果。
class PresenceCheckOutcome {
  const PresenceCheckOutcome({
    required this.missing,
    required this.checkedFiles,
    required this.checkedDirs,
    required this.skippedDirs,
    required this.unknownFiles,
    required this.wasCancelled,
    this.error,
  });

  /// **确认已经不在网盘上**的文件，按目录路径 → 文件名排序。
  ///
  /// 只有经过第二阶段确认的才在这里。仅仅「没在原目录里列到」不够 ——
  /// 文件可能只是被移动到了别的目录（fid 不变、照样能播），拿那个当
  /// 「已删除」会误删用户好好的片子。
  final List<MediaItem> missing;

  /// 有结论的文件数（含「还在」的那些）。
  final int checkedFiles;

  /// 成功列过的目录数。
  final int checkedDirs;

  /// 列目录失败（网络 / 无权限）而**整批没判断**的目录数。
  ///
  /// 这些目录下的文件既不算「在」也不算「没了」—— 与全盘扫描的
  /// 「有目录列失败就不做陈旧清理」是同一条原则：白名单不完整时，
  /// 宁可这次不下结论。
  final int skippedDirs;

  /// 候选文件里**没能确认**的个数（非 `notFound` 的失败，比如限流）。
  ///
  /// 它们留在库里。界面要如实说出来 —— 否则用户看到「检查完成」会以为
  /// 每个文件都被核实过了。
  final int unknownFiles;

  final bool wasCancelled;

  /// 致命错误（凭证失效 / 网盘不支持列目录 / 候选过多）的说明。
  final String? error;

  bool get isComplete => !wasCancelled && error == null;

  /// 这次检查**是否真的可以下结论**。
  ///
  /// 中途取消、撞上致命错误、有目录列失败、或者有文件没能确认时，都不是
  /// 全量结论 —— 界面不能把它说成「媒体库里没有失效文件」。
  bool get isExhaustive =>
      isComplete && skippedDirs == 0 && unknownFiles == 0;

  int get missingBytes =>
      missing.fold<int>(0, (sum, i) => sum + (i.sizeBytes ?? 0));

  /// 没有失效文件时的那句话。
  String get cleanLabel {
    if (isExhaustive) return '媒体库里的 $checkedFiles 个文件都还在网盘上。';
    final parts = <String>[
      if (skippedDirs > 0) '$skippedDirs 个目录没列成功',
      if (unknownFiles > 0) '$unknownFiles 个文件无法确认',
    ];
    return '这次没发现失效文件，但有 ${parts.join('、')}，'
        '它们没有被判定为失效 —— 可以再查一次。';
  }

  PresenceCheckOutcome copyWith({
    List<MediaItem>? missing,
    String? error,
  }) =>
      PresenceCheckOutcome(
        missing: missing ?? this.missing,
        checkedFiles: checkedFiles,
        checkedDirs: checkedDirs,
        skippedDirs: skippedDirs,
        unknownFiles: unknownFiles,
        wasCancelled: wasCancelled,
        error: error ?? this.error,
      );

  @override
  String toString() => 'PresenceCheckOutcome(失效 ${missing.length}, '
      '已查 $checkedFiles, 目录 $checkedDirs/$skippedDirs 跳过, '
      '无法确认 $unknownFiles, '
      '${wasCancelled ? "已取消" : (error == null ? "完成" : "出错：$error")})';
}

/// 「库里的文件还在不在网盘上」的检查器。
///
/// ## 为什么要分两阶段，而不是逐个文件去问
///
/// 网盘没有「按 fid 查存在性」的便宜接口。可用的只有两条路：
///
///   - **列目录**（`listDirectory`）：一次请求拿回一整目录的条目。库里
///     几百个文件往往只落在几十个目录里，所以这是**唯一划算的粗筛**；
///   - **取播放直链**（`resolveStream`）：一次只回答一个 fid，但它是
///     服务端对「这个 fid 还在不在」最直接的答复（不在 → `notFound`）。
///
/// 全用第二条的话，几千个文件就是几千次请求 —— 按 3 QPS 算要十几分钟，
/// 而且每次都带着取链的副作用。全用第一条则会把**被移动过**的文件判成
/// 「已删除」（它不在原目录里，但 fid 还在、照样能播）。
///
/// 所以：先用列目录把「原目录里找不到」的挑出来（通常只有个位数），
/// 再逐个用 `resolveStream` 确认。代价小，而且不会误判移动。
///
/// ## 只认 `notFound`
///
/// 与 `isMissingFileError` 同一条判据（见 `missing_media.dart` 的说明）：
/// 断网、限流、凭证过期都只说明「这次没问成」，文件本身可能好好的。
/// 拿它们去删库是最糟的一类误报 —— 用户一点确认，一部好片子就没了。
///
/// ## 列目录失败的目录**整批不判断**
///
/// 与全盘扫描的「有目录列失败就不做陈旧清理」同一条理由：拿一份不完整的
/// 白名单去下「其余都失效了」的结论，会把一整个目录的片子清空，而原因
/// 只是一次超时。例外是目录本身 `notFound` —— 那说明整个目录被删了，
/// 里面的文件确实该走确认流程。
class LibraryPresenceChecker {
  LibraryPresenceChecker({
    required DriveAdapterRegistry registry,
    required MediaRepository library,
    this.policy = const ScanPolicy(),
    DateTime Function()? clock,
  })  : _registry = registry,
        _library = library,
        _clock = clock ?? DateTime.now;

  final DriveAdapterRegistry _registry;
  final MediaRepository _library;
  final ScanPolicy policy;
  final DateTime Function() _clock;

  /// 单次检查最多逐个确认多少个候选文件。
  ///
  /// 正常情形下候选只有个位数（被删 / 被移动的那几个）。一旦上百，说明
  /// 更像「列目录返回了空页」这类异常，而不是用户真的删了几百个文件。
  /// 那时继续一个个问下去只是把限流线顶穿，而结论反正是不可信的 ——
  /// 所以停下来如实告诉用户，让他去用全盘重扫的「清理失效记录」。
  static const int maxConfirmations = 300;

  /// 一次读多少行库。
  ///
  /// 远高于个人网盘量级（几万个视频已经是很大的库），等于「一次读全」；
  /// 给上限只是防御某种异常路径把内存吃光。
  static const int _readLimit = 100000;

  /// 检查 [provider] 这一家网盘下的全部库内文件。
  ///
  /// 返回的结果**只包含确认失效的文件** —— 调用方拿到的是一份可以直接
  /// 交给用户确认的清单，而不是需要自己再判一遍的原始数据。
  Future<PresenceCheckOutcome> check(
    DriveProvider provider, {
    PresenceCheckCancellation? cancel,
    void Function(PresenceCheckProgress progress)? onProgress,
  }) async {
    final token = cancel ?? PresenceCheckCancellation();
    final adapter = _registry.requireAdapter(provider);

    if (!adapter.capabilities.canListDirectory) {
      throw DriveException(
        type: DriveErrorType.unsupported,
        message: '${provider.displayName} 不支持列目录，无法检查文件是否还在',
      );
    }

    final items = await _itemsOf(provider);
    if (items.isEmpty) {
      diag.info('检查', '${provider.displayName}：库里没有文件，无需检查');
      return const PresenceCheckOutcome(
        missing: [],
        checkedFiles: 0,
        checkedDirs: 0,
        skippedDirs: 0,
        unknownFiles: 0,
        wasCancelled: false,
      );
    }

    // 按目录分组。没有 `dirId` 的条目（手输直链入过库的那种）没法列目录，
    // 直接进候选，靠第二阶段单独确认。
    final byDir = <String, List<MediaItem>>{};
    final dirPathOf = <String, String>{};
    final noDir = <MediaItem>[];
    for (final item in items) {
      if (item.dirId.isEmpty) {
        noDir.add(item);
        continue;
      }
      (byDir[item.dirId] ??= <MediaItem>[]).add(item);
      dirPathOf[item.dirId] = item.dirPath;
    }

    final throttle = RequestThrottle(
      minInterval: policy.minRequestInterval,
      clock: _clock,
    );

    var listedDirs = 0;
    var skippedDirs = 0;
    var checkedFiles = 0;
    var missingCount = 0;
    var cancelled = false;

    /// 「原目录里没找到、需要单独确认」的条目。
    final candidates = <MediaItem>[...noDir];

    void emit({String? path, bool confirming = false}) {
      onProgress?.call(
        PresenceCheckProgress(
          listedDirs: listedDirs,
          totalDirs: byDir.length,
          checkedFiles: checkedFiles,
          totalFiles: items.length,
          missingFiles: missingCount,
          currentPath: path,
          confirming: confirming,
        ),
      );
    }

    emit();

    // -----------------------------------------------------------------
    // 阶段一：逐目录列出网盘上现在有什么
    // -----------------------------------------------------------------
    for (final entry in byDir.entries) {
      if (token.isCancelled) {
        cancelled = true;
        break;
      }
      final dirId = entry.key;
      final path = dirPathOf[dirId] ?? dirId;
      final present = <String>{};
      var pageToken = '';
      var dirState = _DirProbe.listed;

      while (true) {
        await throttle.wait();
        try {
          final page = await adapter.listDirectory(
            dirId: dirId,
            // 第一页必须传 `null`（空串在夸克侧会被当成非法 token）。
            pageToken: pageToken.isEmpty ? null : pageToken,
            pageSize: policy.pageSize,
          );
          for (final e in page.entries) {
            present.add(e.id);
          }
          pageToken = page.nextPageToken ?? '';
        } on DriveException catch (e) {
          // 授权失效不是「某个目录的问题」：后面每个请求都会一样失败，
          // 继续打下去只是把限流线顶穿。上抛给控制器去引导重新登录。
          if (e.needsReauth) rethrow;
          // 目录本身没了 ⇒ 整个目录被删了，里面的文件确实该确认。
          dirState = e.type == DriveErrorType.notFound
              ? _DirProbe.gone
              : _DirProbe.failed;
          break;
        }
        if (pageToken.isEmpty) break;
      }

      listedDirs++;
      if (dirState == _DirProbe.failed) {
        // 这个目录下的文件这次不下任何结论（理由见类文档）。
        skippedDirs++;
        diag.warn('检查', '$path 列目录失败，这 ${entry.value.length} 个文件本次不判断');
        emit(path: path);
        continue;
      }

      for (final item in entry.value) {
        if (dirState == _DirProbe.gone || !present.contains(item.fileId)) {
          candidates.add(item);
        } else {
          checkedFiles++;
        }
      }
      emit(path: path);
    }

    if (cancelled) {
      return PresenceCheckOutcome(
        missing: const [],
        checkedFiles: checkedFiles,
        checkedDirs: listedDirs,
        skippedDirs: skippedDirs,
        unknownFiles: 0,
        wasCancelled: true,
      );
    }

    // 候选太多 ⇒ 更像列目录异常而不是真的删了几百个文件。见
    // [maxConfirmations] 的说明。
    if (candidates.length > maxConfirmations) {
      diag.warn('检查', '候选文件 ${candidates.length} 个，超过单次上限，已中止');
      return PresenceCheckOutcome(
        missing: const [],
        checkedFiles: checkedFiles,
        checkedDirs: listedDirs,
        skippedDirs: skippedDirs,
        unknownFiles: 0,
        wasCancelled: false,
        error: '有 ${candidates.length} 个文件没在原目录里找到，超过了单次核对的'
            '$maxConfirmations 个上限。这更像是列目录出了异常，而不是真的删了'
            '这么多 —— 已中止，请改用「扫描」页的完整扫描（它会顺带清理失效记录）。',
      );
    }

    // -----------------------------------------------------------------
    // 阶段二：逐个确认候选文件到底还在不在
    // -----------------------------------------------------------------
    final missing = <MediaItem>[];
    var unknown = 0;

    for (var i = 0; i < candidates.length; i++) {
      if (token.isCancelled) {
        cancelled = true;
        break;
      }
      final item = candidates[i];
      // 百度按路径寻址：垫一条库里的持久化路径，省掉一次路径翻译请求
      // （那条端点可能正被风控挡着）。夸克侧是空操作。
      adapter.primeFilePath(item.fileId, item.netdiskPath);
      await throttle.wait();
      try {
        await adapter.resolveStream(item.fileId);
        // 取链成功 ⇒ 文件还在（只是可能被挪了位置）。留在库里 ——
        // 下次扫描会把 `dirPath` 修正过来，播放不受影响。
        checkedFiles++;
      } on DriveException catch (e) {
        if (e.needsReauth) rethrow;
        if (isMissingFileError(e)) {
          missing.add(item);
          missingCount++;
        } else {
          // 限流 / 网络 / 取链路由不给 —— 文件可能好好的，不下结论。
          unknown++;
        }
        checkedFiles++;
      } catch (e) {
        unknown++;
        checkedFiles++;
        diag.warn('检查', '${item.netdiskPath} 确认失败：$e');
      }
      emit(path: item.dirPath, confirming: true);
    }

    missing.sort((a, b) {
      final byDir = a.dirPath.compareTo(b.dirPath);
      return byDir != 0 ? byDir : a.name.compareTo(b.name);
    });

    diag.info(
      '检查',
      '${provider.displayName}：${missing.length} 个失效 / '
      '已查 $checkedFiles 个文件 / $listedDirs 个目录'
      '${skippedDirs > 0 ? " / $skippedDirs 个目录列失败" : ""}'
      '${unknown > 0 ? " / $unknown 个无法确认" : ""}'
      '${cancelled ? " / 已取消" : ""}',
    );

    return PresenceCheckOutcome(
      missing: missing,
      checkedFiles: checkedFiles,
      checkedDirs: listedDirs,
      skippedDirs: skippedDirs,
      unknownFiles: unknown,
      wasCancelled: cancelled,
    );
  }

  /// 库里这家网盘的全部媒体项。
  ///
  /// ⚠️ **一次读完，不分页**。`listItems` 的排序只按 `dirPath`，同一目录下
  /// 的文件之间没有稳定次序 —— 用 `offset` 分页时，两页之间可能重复或漏掉
  /// 行，而这里漏掉一行等于「少检查一个文件」（静默），重复一行则会让
  /// 后面的核对白做。检查本身要跑几分钟，多物化几千行不值得为它冒险。
  Future<List<MediaItem>> _itemsOf(DriveProvider provider) async {
    final all = await _library.listItems(limit: _readLimit);
    return [
      for (final item in all)
        if (item.provider == provider) item,
    ];
  }
}

/// 一个目录在阶段一里的三种结局。
enum _DirProbe {
  /// 列成功 —— 目录里现在的条目就是权威白名单。
  listed,

  /// 目录本身 `notFound` —— 整个目录被删了，里面的文件走确认流程。
  gone,

  /// 列失败（网络 / 无权限 / 限流）—— 这个目录下的文件本次不判断。
  failed,
}
