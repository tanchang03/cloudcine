import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/diagnostics/diag_log.dart';
import '../../core/utils/drive_paths.dart';
import '../../core/utils/file_names.dart';
import '../../core/utils/filename_parser.dart';
import '../../core/utils/media_category.dart';
import '../../core/utils/subtitle_formats.dart';
import '../../core/utils/video_formats.dart';
import '../../domain/adapters/media_repository.dart';
import '../../domain/entities/follow_dir.dart';
import '../../domain/entities/media_item.dart';
import '../../domain/entities/media_work.dart';
import '../../domain/entities/playback_preference.dart';
import '../../domain/entities/work_poster.dart';
import '../../domain/entities/subtitle_track.dart';
import '../../domain/entities/drive_provider.dart';
import '../../domain/entities/scan_cursor.dart';
import '../../domain/services/follow_plan.dart';
import '../../domain/services/playback_progress.dart';
import '../../domain/services/skip_learning.dart';
import 'app_database.dart';
import 'progress_store.dart';

/// 把 [list] 按每段最多 [size] 个切成若干片（顺序不变）。
///
/// ⛔ 这里**刻意不用 `package:collection` 的 `chunked`**：本机 pub-cache 里的
///    collection 1.19.1 没有这个方法（实测报 `undefined_method`），
///    而这段逻辑只有四行，不值得为它引一个包、更不值得让「能不能编译」
///    取决于一个第三方包里有没有某个扩展方法。
///
/// 用途只有一个：`IN (…)` 的占位符数量上限。SQLite 的
/// `SQLITE_MAX_VARIABLE_NUMBER` 是 **999**，超了直接抛
/// `too many SQL variables`。
List<List<T>> _chunkedList<T>(List<T> list, int size) {
  if (list.isEmpty) return const [];
  final out = <List<T>>[];
  for (var i = 0; i < list.length; i += size) {
    final end = i + size;
    out.add(list.sublist(i, end < list.length ? end : list.length));
  }
  return out;
}

/// 基于 drift 的媒体索引库实现。
///
/// ## 两处刻意为之的设计
///
/// 1. **upsert 不动 `firstSeenAt`**。它决定「最近添加」排序，被每次扫描
///    刷新的话，老片子会天天冒到列表最前。
/// 2. **刮削结果不被本地解析覆盖**。作品行的 upsert 在 `source == online`
///    时保留原有的标题/海报/简介 —— 否则「扫一遍」就会把辛苦刮来的海报
///    冲成文件名。
///
/// ## 播放进度：**写透**到独立进度库
///
/// 三个写方法（[markPlayed] / [saveResumePosition] / [saveMaxPosition]）
/// 除了写 `media_items` 那三列，还会同步写一份到 [ProgressStore]。
///
/// 方向是**单向**的，这一点必须说清楚：
///
///   * **写的时候**：库列与进度库**都写**（进度库是主，库列是投影）；
///   * **读的时候**：全部读库列，**一次都不读进度库**。
///
/// 于是「进度库是唯一真源、库列只是它的物化视图」这个关系成立，而二十多处
/// SQL 查询（排序、聚合、进度条）一行都不用改。让投影追上真源的那一步是
/// [applyProgressSnapshot]。
///
/// [progress] 可空：单测里大量用例只关心库本身，不该被迫造一个进度文件。
class DriftMediaRepository implements MediaRepository {
  DriftMediaRepository(this._db, {ProgressStore? progress})
      : _progress = progress;

  final AppDatabase _db;

  /// 独立进度库。为 `null` 时所有写透都是**无操作**（单测的常见形态）。
  final ProgressStore? _progress;

  /// `IN (…)` 里一次最多塞几个占位符。
  ///
  /// SQLite 的变量上限是 **999**（`SQLITE_MAX_VARIABLE_NUMBER`），超了直接抛
  /// `too many SQL variables`。留出余量取 400，与 Android 端
  /// `LibraryDb.refreshWorkStats` / `pruneMissingItems` 用的是同一个数字。
  static const int _sqlChunk = 400;

  // -------------------------------------------------------------------
  // 写入
  // -------------------------------------------------------------------

  @override
  Future<void> upsertItems(List<MediaItem> items, {DateTime? now}) async {
    if (items.isEmpty) return;
    final ts = now ?? DateTime.now();

    await _db.batch((batch) {
      for (final item in items) {
        // 两道写入：全量（含 firstSeenAt）用于插入；
        // 冲突时只更新「会变」的字段，firstSeenAt 保持原值。
        batch.insert(
          _db.mediaItems,
          _toCompanion(item, firstSeenAt: ts),
          onConflict: DoUpdate(
            (_) => _toCompanion(item, firstSeenAt: ts, skipFirstSeen: true),
            target: [_db.mediaItems.id],
          ),
        );
      }
    });
  }

  @override
  Future<int> deleteItemsNotIn(
    DriveProvider provider,
    Set<String> keepIds,
  ) async {
    final deleted = await (_db.delete(_db.mediaItems)
          ..where((t) =>
              t.provider.equals(provider.id) & t.id.isNotIn(keepIds.toList())))
        .go();

    // 关联的字幕引用一并清掉。**不做级联删除**（没建外键），
    // 因为外键会让「先写媒体项、后写作品」的续扫中间态无法落库。
    if (deleted > 0) {
      await _db.customStatement(
        'DELETE FROM subtitle_refs WHERE item_id NOT IN '
        '(SELECT id FROM media_items)',
      );
      // 播放偏好同样按「孤儿」口径清。挂在同一条 DELETE 后面而不是各写
      // 一遍删除条件：判据（哪些 item_id 还在库里）只有一份，两边写两遍
      // 迟早会漂移成「字幕清了、偏好没清」—— 那种残留没有任何界面能看到。
      await _db.customStatement(
        'DELETE FROM playback_prefs WHERE item_id NOT IN '
        '(SELECT id FROM media_items)',
      );
    }
    return deleted;
  }

  @override
  Future<bool> deleteItem(String itemId) async {
    // 先读后删：删完就再也拿不到 `group_key`，而重算作品计数要用它。
    final row = await (_db.select(_db.mediaItems)
          ..where((t) => t.id.equals(itemId)))
        .getSingleOrNull();
    if (row == null) return false;

    await (_db.delete(_db.mediaItems)..where((t) => t.id.equals(itemId))).go();
    // 字幕引用挂在媒体项上，而两张表之间**没有外键**（续扫的中间态需要
    // 「有媒体项、没作品行」，见 `MediaItems.groupKey` 的注释）。所以这里
    // 必须手动清 —— 漏掉的话它们会永远躺在表里，在任何界面上都看不到。
    await (_db.delete(_db.subtitleRefs)
          ..where((t) => t.itemId.equals(itemId)))
        .go();
    // 播放偏好挂在同一条文件上，同样没有外键。不清的话，下次扫描如果网盘上
    // 又出现了**同一个 fid**（用户删了又传回来），那部片会莫名其妙地带着
    // 上一次的设置开始播 —— 用户完全无法解释这件事。
    await (_db.delete(_db.playbackPrefs)
          ..where((t) => t.itemId.equals(itemId)))
        .go();

    await _recountWork(row.groupKey);
    return true;
  }

  @override
  Future<int> deleteWork(String groupKey) async {
    // 折叠进来的源作品行一起删：与 `itemsForWork` 的并集口径保持一致。
    // 只删目标自己的话，「移除整部剧」会留下一半文件在库里 —— 那是一次
    // 静默的数据变脏，没有任何界面会报错。
    final merged = await (_db.selectOnly(_db.mediaWorks)
          ..addColumns([_db.mediaWorks.key])
          ..where(_db.mediaWorks.mergedInto.equals(groupKey)))
        .get();
    final keyList = <String>{
      groupKey,
      ...merged.map((r) => r.read(_db.mediaWorks.key)).whereType<String>(),
    }.toList(growable: false);

    final rows = await (_db.selectOnly(_db.mediaItems)
          ..addColumns([_db.mediaItems.id])
          ..where(_db.mediaItems.groupKey.isIn(keyList)))
        .get();
    await _deleteSubtitleRefsFor(
      rows.map((r) => r.read(_db.mediaItems.id)).whereType<String>().toList(),
    );

    // 播放偏好按 **`group_key`** 删，而不是按上面那串 item_id —— 偏好行上
    // 记着「当时它属于哪部作品」，所以即使某个 fid 早被重扫换掉、它的偏好
    // 还挂在库里，也能被这一次一并带走，不留孤儿。
    await (_db.delete(_db.playbackPrefs)
          ..where((t) => t.groupKey.isIn(keyList)))
        .go();

    final deleted = await (_db.delete(_db.mediaItems)
          ..where((t) => t.groupKey.isIn(keyList)))
        .go();
    await (_db.delete(_db.mediaWorks)..where((t) => t.key.isIn(keyList))).go();
    return deleted;
  }

  /// 按媒体项 id 批量删字幕引用。
  ///
  /// ⚠️ **必须分批**：SQLite 的宿主参数上限默认 999，而「一部几百集的剧、
  /// 每集两条字幕」是很常见的量级。一次全塞进去会在库够大时才炸 —— 这种
  /// 只在数据量上去之后才复现的问题最难查，所以这里提前分片。
  Future<void> _deleteSubtitleRefsFor(List<String> itemIds) async {
    const chunkSize = 500;
    for (var i = 0; i < itemIds.length; i += chunkSize) {
      var end = i + chunkSize;
      if (end > itemIds.length) end = itemIds.length;
      await (_db.delete(_db.subtitleRefs)
            ..where((t) => t.itemId.isIn(itemIds.sublist(i, end))))
          .go();
    }
  }

  /// 重算一个作品行的三个计数与「最近修改」。
  ///
  /// ⚠️ 走**存值**口径（只数 `group_key` 等于它的行），不能用 `listWorks`
  /// 那套并集：折叠进来的源作品由 `listWorks` 在**读的时候**并进去，
  /// 这里再并一次就会被数两遍。
  ///
  /// 这里不删作品行 —— 「最后一个文件删完之后顺手删掉空作品」是一条产品
  /// 决定，由 `MissingMediaController` 判断，仓储不做这个假设。
  Future<void> _recountWork(String groupKey) async {
    final rows = await (_db.select(_db.mediaItems)
          ..where((t) => t.groupKey.equals(groupKey)))
        .get();

    DateTime? latest;
    for (final r in rows) {
      final t = r.modifiedAt;
      if (t == null) continue;
      if (latest == null || t.isAfter(latest)) latest = t;
    }

    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(groupKey)))
        .write(
      MediaWorksCompanion(
        itemCount: Value(rows.length),
        totalBytes:
            Value(rows.fold<int>(0, (n, r) => n + (r.sizeBytes ?? 0))),
        seasonCount:
            Value(rows.map((r) => r.season ?? 0).where((s) => s > 0).toSet().length),
        lastModifiedAt: Value(latest),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  @override
  Future<void> upsertWorks(
    List<MediaWork> works, {
    DateTime? now,
    bool overrideManual = false,
  }) async {
    if (works.isEmpty) return;
    final ts = now ?? DateTime.now();

    // 先读回这批 key 的已有行，在 Dart 侧完成合并。
    //
    // 为什么不用 SQL 的 `DO UPDATE ... SET title = <旧列>`：
    // 那要求把「保留哪几列」写成 SQL 表达式，既没法用纯 Dart 单测覆盖，
    // 也容易写错而**静默**生效 —— `Value(old.title)` 看着像「保留旧值」，
    // 实际是把列对象当成字面量写进去。作品数远小于媒体项数，
    // 多一次 SELECT 换确定的语义是划算的。
    final keys = works.map((w) => w.key).toList(growable: false);
    final existingRows = await (_db.select(_db.mediaWorks)
          ..where((t) => t.key.isIn(keys)))
        .get();
    final existing = <String, MediaWork>{
      for (final row in existingRows) row.key: _toWork(row),
    };

    await _db.batch((batch) {
      for (final w in works) {
        final merged = mergeWorkForUpsert(
          w,
          existing[w.key],
          ts,
          overrideManual: overrideManual,
        );
        batch.insert(
          _db.mediaWorks,
          _workCompanion(merged),
          onConflict: DoUpdate(
            (_) => _workCompanion(merged),
            target: [_db.mediaWorks.key],
          ),
        );
      }
    });
  }

  @override
  Future<MediaWork?> customizeWork(
    String key, {
    required String title,
    required MediaCategory category,
    DateTime? now,
  }) async {
    final work = await workByKey(key);
    if (work == null) return null;

    // 清掉在线海报之后，封面**回落到网盘缩略图**（作品名下的文件各自带着
    // 一张服务端预览图）。不查这一次的话，「自定义」之后整墙变成灰块 ——
    // 用户要的是「去掉刮错的那张」，不是「这部从此没有封面」。
    final drivePoster = WorkPoster.fromItems(await itemsForWork(key));

    final custom = work.customized(
      title: title,
      category: category,
      updatedAt: now ?? DateTime.now(),
      drivePoster: drivePoster,
    );

    // 整行写，**不过 `mergeWorkForUpsert`** —— 那边有一条「海报地址永不为空」
    // 的兜底规则，会把这里刚刚清掉的 `posterUrl` 用库里那张刮错的海报补回来。
    // 详见接口文档。
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key)))
        .write(_workCompanion(custom));
    return custom;
  }

  /// 合并「本次扫描看到的作品」与「库里已有的作品」。
  ///
  /// ## 为什么需要这一步
  ///
  /// 场景：第一次扫描走了 TMDB，刮到了海报和简介；用户第二天往网盘里加了
  /// 一集再扫一遍，这部作品重新经过**文件名解析**。若不保护，海报就会被
  /// 文件名顶掉 —— 而且用户看不出发生了什么，只会觉得「海报怎么没了」。
  ///
  /// 反过来，当本次结果**就是**刮削结果时一定要覆盖：那正是重新刮削的意义。
  ///
  /// ## 三组字段的不同处理
  ///
  /// | 字段 | 规则 |
  /// |---|---|
  /// | 元数据（标题/简介/海报/评分…） | 保护模式下取旧值；旧值缺失时用新值补空 |
  /// | 计数（itemCount/totalBytes） | 永远取新值 —— 它反映本次扫描看到的真实文件集合 |
  /// | `lastPlayedAt` | 永远保留旧值 —— 播放记录与扫描无关 |
  ///
  /// 暴露成 `static` 是为了能脱离数据库单测。
  static MediaWork mergeWorkForUpsert(
    MediaWork incoming,
    MediaWork? existing,
    DateTime ts, {
    bool overrideManual = false,
  }) {
    if (existing == null) {
      return incoming.copyWith(
        // 新作品首次入库时补 firstSeenAt：WorkSeedBook.build 没传这列，
        // 但「最近添加」排序需要它。用 ts（本次扫描时刻）兜底。
        firstSeenAt: incoming.firstSeenAt ?? ts,
        updatedAt: ts,
      );
    }

    // 「用户自定义过的行」：元数据一个字段都不动，只更新扫描的产物。
    //
    // 判据里必须**同时**有 `incoming.source == online` 和 `!overrideManual`：
    //
    //   - 只看「existing 是 manual」就整行冻结 → 连本地重扫也进不来。而本地
    //     重扫恰恰是**该**进来的：`year` 要靠文件名解析补回、`posterUrl`
    //     要靠网盘缩略图补回（见 `MediaWork.customized` 的文档）。冻死它
    //     等于用户自定义完，这部作品就永远既没有封面也没有年份；
    //   - 不看 `overrideManual` → 用户点「刮削」按钮再也救不回来：库里一个
    //     字段没变，而 `WorkScraper` 已经按流水线命中结果返回了
    //     「已刮削：xxx」—— 界面在撒谎。
    //
    // 所以要拦的只有一种写入：**不是用户点出来的**在线刮削结果
    // （扫描期自动刮削，`ScanService` 那条）。
    //
    // ⚠️ 这条分支在「自定义」功能上线前是死代码（那时没有任何一行会是
    // `manual`），所以它对老库零风险；但它管的是**用户刚改对的东西**，
    // 删掉不会有编译错误，只会有「重扫一次又变回去了」的投诉。
    if (existing.source == ScrapeSource.manual &&
        incoming.source == ScrapeSource.online &&
        !overrideManual) {
      return existing.copyWith(
        itemCount: incoming.itemCount,
        totalBytes: incoming.totalBytes,
        seasonCount: incoming.seasonCount,
        lastModifiedAt: incoming.lastModifiedAt,
        updatedAt: ts,
      );
    }

    // 「保护模式」：本次是文件名解析，而库里已有的是刮削结果
    // （`manual` 也算 —— 用户手工改过的当然更不能被文件名顶掉）。
    final protect = incoming.source == ScrapeSource.local &&
        existing.source != ScrapeSource.local;

    // 海报/背景图**换了 URL** 时必须丢掉本地缓存文件名：缓存是按内容
    // 命名的旧图，留着会让详情页一直显示上一版海报。
    //
    // `incoming.posterUrl == null` 也算「没换」：那种情况下上面保留了旧地址，
    // 缓存文件名自然也该跟着保留（否则两个字段会互相矛盾）。
    //
    // ⚠️ **重扫不换封面**：追剧检查 / 文件夹「发现」会周期性重跑发现，
    //    而封面是「目录下第一条带缩略图的项」派生出来的，受目录列出顺序
    //    与夸克预览图异步生成影响 —— 同一次重扫挑中的帧可能和上次不同，
    //    导致 `posterFaceX` 在 null / 非 null 之间反复横跳、比例遮罩时有时无。
    //    所以：**本次只是文件名解析（`source == local`）且库里已有封面时，
    //    保留旧封面（地址 + 锚点一起留）**；只在旧封面缺失时才用本次补上
    //    （夸克后来才生成预览图的情况）。用户主动重刮削（`source == online`）
    //    或自定义走别的通道，不会进这个分支。
    final reScanKeepsPoster = !protect &&
        incoming.source == ScrapeSource.local &&
        existing.posterUrl != null &&
        existing.posterUrl!.isNotEmpty;
    final keepPosterFile = protect ||
        reScanKeepsPoster ||
        incoming.posterUrl == existing.posterUrl;
    final keepBackdropFile = protect || incoming.backdropUrl == existing.backdropUrl;

    // **生效后的类型列表**：用户手动编辑过的优先，其次保护模式下沿用库里的，
    // 否则用本次的。
    //
    // 抽出来只算一次，是为了让 `category` 与 `genres` 两列永远基于**同一份
    // 输入** —— 各算各的会造出「分类是按 A 折算的、`genres` 存的却是 B」
    // 这种自相矛盾的行，而它不会报错，只会在下一次刮削时算出一个莫名其妙的
    // 分类。
    //
    // ⚠️ `genresManual` 那条排在最前：用户手敲的类型不能被刮削整份覆盖。
    // 这不是「保护模式」的特例 —— 重刮削（`incoming.source == online`）
    // 本来是会覆盖的，但用户的手动编辑比刮削的权威更高。
    final effectiveGenres = existing.genresManual
        ? existing.genres
        : (protect && existing.genres.isNotEmpty
            ? existing.genres
            : incoming.genres);

    // 海报地址**永不为空**：本次算不出新地址时保留旧的。
    //
    // 为什么不能让它变成 null：网盘缩略图地址是「扫描那一刻服务端有没有
    // 生成预览图」的快照（实测视频里约七成有）。某一次扫描恰好没拿到，
    // 写 null 会让这张海报从墙上消失 —— 而盘上的缓存文件还在，
    // 只是没人再去引用它。地址本身是稳定的（TMDB 内容寻址；
    // 夸克按 fid 固定），所以「旧的留着」没有任何副作用。
    final resolvedPosterUrl = reScanKeepsPoster
        ? existing.posterUrl
        : (_preferOld(protect, existing.posterUrl, incoming.posterUrl) ??
            existing.posterUrl);

    return MediaWork(
      key: incoming.key,
      provider: incoming.provider,
      kind: incoming.kind,
      // 分类：**用户手动指定的优先于一切自动判定**，而「用户显式发起的那次
      // 写入」本身就是最高优先级的判定 —— 它由 `WorkScraper._categoryFor`
      // 按完整优先级算好，这里照抄即可（`overrideManual` 那条）。
      //
      // 其余情况（扫描期写入，`overrideManual == false`）：
      //
      //   - `existing.categoryManual == true` 时保留用户选的那个分类 ——
      //     `fromGenres` / `incoming.category` 都不能覆盖它。这是「手动覆盖」
      //     的核心语义：用户说了算，而且它**只挡无人值守的自动刮削**；
      //   - 没有手动标记时**永远取新值，但新值要先把 `genres` 折算进去**。
      //     「永远取新值」不能改：放进 `protect` 分支会有一个很难查的后果 ——
      //     第一次扫描时判成「其他」的作品，之后无论怎么重扫都修不回来
      //     （保护模式会一直保留那个旧的「其他」）；
      //   - 只看 `incoming.category` 也不够：扫描期的
      //     `MediaCategoryGuesser.guess` 拿不到 `genres`（那时还没刮削），
      //     所以重扫一部已刮削的作品时，incoming 那个分类是按目录名 / 结构
      //     重算的**旧口径**。直接用它会把刮削刚修正过来的分类冲回去 ——
      //     用户看到的是「刮削后进了动漫栏，加一集重扫又回电影栏」。所以拿
      //     [effectiveGenres] 再折算一次；`fromGenres` 给不出结论时（剧情 /
      //     科幻这类不改变栏目）才退回 `incoming.category` —— 与
      //     `WorkScraper._categoryFor` 是同一套口径。
      //
      // ⚠️ `overrideManual`（详情页「刮削」/「手动」两个按钮）走第一条：
      // 分类已经由 `WorkScraper._categoryFor` 按完整优先级算过一遍 —— 包括
      // 「手动通道忽略旧锁、按本次刮削重判」那条。这里再拿
      // `existing.categoryManual` 拦一次，等于把刚算对的结论原地扔掉：日志里
      // 明明写着「分类判定：纪录片 → 剧集（对话框手选 override=剧集）」，
      // 落库的却还是纪录片 —— 用户看到的是「类型设置没生效」，而且查不到
      // 任何痕迹（界面还弹了「已刮削：…」）。自动通道（扫描期那条）**不传**
      // `overrideManual`，仍然被锁挡住 —— 锁的本意就是挡无人值守的自动刮削。
      category: overrideManual
          ? incoming.category
          : (existing.categoryManual
              ? existing.category
              : (MediaCategoryGuesser.fromGenres(effectiveGenres) ??
                  incoming.category)),
      // 锁跟着**同一次判定**走：`_apply` 已经把「用户这次选没选类型」写进
      // `incoming.categoryManual`（选了 → `true` 锁住；「自动」→ 沿用旧锁）。
      // 无条件取旧值会把「手动选了类型」这个动作丢掉 —— 分类当场是对的，
      // 但没锁上，下一次自动刮削就能把它冲回去。
      //
      // 用 `||`（只增不减）：这个项目里**没有解锁入口**，锁只由用户的显式
      // 操作置上；写成纯 `incoming.categoryManual` 反而会在某个调用方漏抄
      // 该字段时静默解锁。
      categoryManual: overrideManual
          ? (incoming.categoryManual || existing.categoryManual)
          : existing.categoryManual,
      title: protect ? existing.title : incoming.title,
      originalTitle: _preferOld(protect, existing.originalTitle, incoming.originalTitle),
      year: _preferOld(protect, existing.year, incoming.year),
      overview: _preferOld(protect, existing.overview, incoming.overview),
      // 海报地址**永不为空**：本次算不出新地址时保留旧的。
      //
      // 为什么不能让它变成 null：网盘缩略图地址是「扫描那一刻服务端有没有
      // 生成预览图」的快照（实测视频里约七成有）。某一次扫描恰好没拿到，
      // 写 null 会让这张海报从墙上消失 —— 而盘上的缓存文件还在，
      // 只是没人再去引用它。地址本身是稳定的（TMDB 内容寻址；
      // 夸克按 fid 固定），所以「旧的留着」没有任何副作用。
      posterUrl: resolvedPosterUrl,
      // 锚点跟着地址走：地址没换（`resolvedPosterUrl == existing.posterUrl`）
      // 就说明还是同一张图，旧的锚点继续有效 —— 用 `??` 兜一手老库里的
      // null（`posterFaceX` 是 v5 才加的列，v5 之前入库的作品该列都是空）。
      // 地址换了就必须取本次的锚点：新图可能是 2:3 的 TMDB 海报，
      // 那种图根本没有锚点，本次算出来就是 null —— 这里的 null 是**结论**，
      // 不是缺失，所以不能回退到旧值（否则会拿剧中帧的人脸位置去裁海报）。
      // 锚点跟地址走：保留的是哪张图，就沿用那张图的锚点。
      //   - 旧图（地址没换）→ 用旧锚点；旧库（v5 之前）锚点列为空、且本次仍是
      //     同一张图时，才用本次解析出的锚点补上。`incoming.posterUrl ==
      //     existing.posterUrl` 这条闸门确保「补」的一定是**同一张图**的锚点，
      //     绝不用另一条本地帧的人脸位置去裁旧图（见 `reScanKeepsPoster`）。
      //   - 新图（地址换了）→ 用新图的锚点。
      posterFaceX: resolvedPosterUrl == existing.posterUrl
          ? (existing.posterFaceX ??
              (incoming.posterUrl == existing.posterUrl
                  ? incoming.posterFaceX
                  : null))
          : incoming.posterFaceX,
      posterFile: keepPosterFile
          ? (existing.posterFile ?? incoming.posterFile)
          : incoming.posterFile,
      backdropUrl: _preferOld(protect, existing.backdropUrl, incoming.backdropUrl),
      backdropFile: keepBackdropFile
          ? (existing.backdropFile ?? incoming.backdropFile)
          : incoming.backdropFile,
      rating: _preferOld(protect, existing.rating, incoming.rating),
      genres: effectiveGenres,
      genresManual: existing.genresManual,
      onlineId: _preferOld(protect, existing.onlineId, incoming.onlineId),
      source: protect ? existing.source : incoming.source,
      scrapedAt: protect ? existing.scrapedAt : incoming.scrapedAt,
      itemCount: incoming.itemCount,
      totalBytes: incoming.totalBytes,
      // 季数与 `itemCount` 同类：都是**本次扫描看到的文件集合**的产物。
      seasonCount: incoming.seasonCount,
      // `lastModifiedAt` 永远取本次扫描的值：它是作品下所有文件
      // `modifiedAt` 的最大值，重扫就是为了更新它。
      lastModifiedAt: incoming.lastModifiedAt,
      // `firstSeenAt` 保留旧值：它决定「最近添加」排序，被每次扫描刷新的话，
      // 老片子会天天冒到列表最前。
      firstSeenAt: existing.firstSeenAt ?? incoming.firstSeenAt,
      lastPlayedAt: existing.lastPlayedAt ?? incoming.lastPlayedAt,
      // ⚠️ 折叠标记**只认旧值**，且**不受 `protect` 影响**。
      //
      // 本次扫描造出来的行 `mergedInto` 恒为 `null`（`WorkSeed.build` 不填
      // 这一列），照抄新值等于**每次重扫都把所有合并悄悄拆开** —— 用户看到
      // 「明明合成一个格子的两部片子又变回两个」，而他什么都没做。
      //
      // 走 `protect` 也不行：`protect` 是「元数据要不要被刮削覆盖」的开关，
      // 重刮削（`incoming.source == online`）时它是 `false`，那时照样会把
      // 合并拆掉。这一列与刮削无关，所以无条件取旧值。
      mergedInto: existing.mergedInto,
      // ⚠️ 手标的片头区间与 `mergedInto` **同一条规矩**：本次扫描造出来的行
      // 这两列恒为 `null`（`WorkSeed.build` 不填），照抄新值等于**每次重扫
      // 都把用户标好的片头抹掉**。而用户看到的是「跳片头时灵时不灵」——
      // 他重扫一次就失效一次，根本不会想到这两件事有关。
      //
      // 也不能走 `protect`：那是「元数据要不要被刮削覆盖」的开关，
      // 与播放偏好无关。
      introStartMs: existing.introStartMs,
      introEndMs: existing.introEndMs,
      // ⚠️ v19 的手标片尾偏移与上面两列**同一条规矩**（它本来就是同一组：
      // 用户在一次「标片头」动作里标的）。漏抄这一列的表现与漏抄片头一样 ——
      // 「重扫一次，跳片尾就失效一次」。
      outroOffsetMs: existing.outroOffsetMs,
      // ⚠️ 学习出来的 5 列与上面两组**同一条规矩**：本次扫描造出来的行
      // 这 5 列恒为默认值，照抄新值等于**每次重扫都把攒了好几集才学出来的
      // 片头 / 片尾抹掉**。而用户看到的是「它又不会跳了」—— 他重扫一次就
      // 失效一次，根本不会想到这两件事有关（而且重学要再看好几集）。
      //
      // 也不能走 `protect`：那是「元数据要不要被刮削覆盖」的开关，
      // 与播放行为无关。
      learnedIntroStartMs: existing.learnedIntroStartMs,
      learnedIntroEndMs: existing.learnedIntroEndMs,
      learnedOutroOffsetMs: existing.learnedOutroOffsetMs,
      learnedSamples: existing.learnedSamples,
      learnedAt: existing.learnedAt,
      // ⚠️ 追剧四列与 `mergedInto` / `introStartMs` **同一条规矩**：本次扫描
      // 造出来的行这四列恒为默认值（`WorkSeed.build` 不填它们），照抄新值
      // 等于**每次重扫都取消追剧、并把角标清零** —— 用户看到的是
      // 「明明在追的剧，扫一次就不追了」，而他什么都没做。
      //
      // 也不能走 `protect`：那是「元数据要不要被刮削覆盖」的开关，
      // 与追更状态无关，重刮削（`incoming.source == online`）时它是 `false`，
      // 那时照样会把追剧状态抹掉。这一组与刮削无关，所以无条件取旧值。
      followed: existing.followed,
      followStartedAt: existing.followStartedAt,
      followCheckedAt: existing.followCheckedAt,
      newItemCount: existing.newItemCount,
      updatedAt: ts,
    );
  }

  /// 保护模式下优先保留旧值；旧值缺失时用新值补空。
  ///
  /// 「旧值缺失就补空」是有意的：文件名解析至少能给出年份，
  /// 而 TMDB 偶尔返回没有年份的条目 —— 这时把 `2023` 丢掉是净损失。
  static T? _preferOld<T>(bool protect, T? oldValue, T? newValue) =>
      protect ? (oldValue ?? newValue) : newValue;

  @override
  Future<MediaWork?> workByKey(String key) async {
    final row = await (_db.select(_db.mediaWorks)
          ..where((t) => t.key.equals(key))
          ..limit(1))
        .getSingleOrNull();
    return row == null ? null : _toWork(row);
  }

  @override
  Future<List<MediaWork>> allWorks() async {
    // **不滤** `merged_into`：自动归一要靠它看到「这一行已经折走了」。
    // 按 `key` 排是为了确定性（规划器的兜底 tiebreak 就靠它）。
    final rows = await (_db.select(_db.mediaWorks)
          ..orderBy([(t) => OrderingTerm.asc(t.key)]))
        .get();
    return rows.map(_toWork).toList();
  }

  @override
  Future<int> mergeWorksInto(
    String targetKey,
    List<String> sourceKeys,
  ) async {
    final t = _db.mediaWorks;

    // 目标必须存在，否则一条都不动。
    //
    // ⚠️ 这不是「防御性编程」而是**必需的前置检查**：折叠是「源指向目标」
    // 的引用，目标不存在的话列表里会凭空少掉几部作品，而它们指向的
    // 目标根本不在库里 —— 用户既看不到它们，也没有任何入口能撤销。
    final target = await (_db.select(t)
          ..where((x) => x.key.equals(targetKey))
          ..limit(1))
        .getSingleOrNull();
    if (target == null) return 0;

    // 目标自己必须**不是**别名行。把一个别名当目标会形成链
    // （A←B←C），而链上任何一环被单独撤销都会把后面的节点孤儿化。
    if ((target.mergedInto ?? '').isNotEmpty) return 0;

    final wanted = sourceKeys.where((k) => k != targetKey).toSet().toList();
    if (wanted.isEmpty) return 0;

    // 只折「根」行：已经带标记的（无论指向谁）跳过。
    // 这条把「链」从数据层面堵死，不依赖调用方守规矩。
    final rows = await (_db.select(t)
          ..where((x) => x.key.isIn(wanted) & x.mergedInto.isNull()))
        .get();
    if (rows.isEmpty) return 0;

    final keys = rows.map((r) => r.key).toList();
    await (_db.update(t)..where((x) => x.key.isIn(keys))).write(
      MediaWorksCompanion(mergedInto: Value(targetKey)),
    );

    // 源作品上已有的播放时间必须搬到目标作品上来。
    //
    // 折叠之后列表 / 「最近播放」/ 角标都只看**目标**那一行，而
    // `media_items.group_key` 不搬 —— 源行上那个 `last_played_at` 就此
    // 变成没人读的孤儿。表现是「昨天刚看完，今天自动归一之后那部片从
    // 最近播放里消失了」。`markPlayed` 只管得着**合并之后**的播放，
    // 合并之前攒下的这些只能在这里补。
    //
    // 取 MAX（只前进）：目标自己可能已经因为别的播放而更新过。
    final playedRows = await (_db.selectOnly(t)
          ..addColumns([t.lastPlayedAt])
          ..where(t.key.isIn(keys) & t.lastPlayedAt.isNotNull()))
        .get();
    DateTime? latest;
    for (final r in playedRows) {
      final at = r.read(t.lastPlayedAt);
      if (at != null && (latest == null || at.isAfter(latest))) latest = at;
    }
    if (latest != null &&
        (target.lastPlayedAt == null ||
            latest.isAfter(target.lastPlayedAt!))) {
      await (_db.update(t)..where((x) => x.key.equals(targetKey)))
          .write(MediaWorksCompanion(lastPlayedAt: Value(latest)));
    }
    return keys.length;
  }

  @override
  Future<int> unmergeWorks(List<String> sourceKeys) async {
    if (sourceKeys.isEmpty) return 0;
    final t = _db.mediaWorks;
    // 只清真的带标记的那些 —— 返回值是「实际改了几行」，调用方用它决定
    // 要不要提示「已撤销」。
    final rows = await (_db.select(t)
          ..where((x) => x.key.isIn(sourceKeys) & x.mergedInto.isNotNull()))
        .get();
    if (rows.isEmpty) return 0;

    final keys = rows.map((r) => r.key).toList();
    // 直接写 SQL 而不是 `copyWith(mergedInto: null)`：`copyWith` 的 `??`
    // 把 `null` 当成「不改」，用它撤销会**静默失败**（返回值还说是成功）。
    await (_db.update(t)..where((x) => x.key.isIn(keys))).write(
      const MediaWorksCompanion(mergedInto: Value(null)),
    );
    return keys.length;
  }

  @override
  Future<List<MediaWork>> mergedSourcesOf(String targetKey) async {
    final rows = await (_db.select(_db.mediaWorks)
          ..where((t) => t.mergedInto.equals(targetKey))
          ..orderBy([(t) => OrderingTerm.asc(t.key)]))
        .get();
    return rows.map(_toWork).toList();
  }

  @override
  Future<void> upsertSubtitles(
    List<SubtitleRef> refs, {
    DateTime? now,
  }) async {
    if (refs.isEmpty) return;
    await _db.batch((batch) {
      for (final ref in refs) {
        batch.insert(
          _db.subtitleRefs,
          _toSubtitleCompanion(ref),
          onConflict: DoUpdate(
            (_) => _toSubtitleCompanion(ref),
            target: [_db.subtitleRefs.id],
          ),
        );
      }
    });
  }

  @override
  Future<int> deleteSubtitlesNotIn(
    DriveProvider provider,
    Set<String> keepItemIds,
  ) async {
    // 白名单为空时**什么都不删**：那通常意味着「本次一个字幕都没配上」
    // （比如这个网盘的字幕本来就很少），按空白名单删会把整库字幕清空。
    if (keepItemIds.isEmpty) return 0;

    // 字幕表里没有 provider 列（字幕是挂到媒体项上的），所以先取该网盘
    // 的全部媒体项 id，在 Dart 侧算差集，再按 id 删。
    //
    // 不写成一条 SQL 的子查询：`NOT IN` 配上几千个 id 的占位符会撞上
    // SQLite 的变量数量上限（默认 999），而媒体库上万条是常态。
    final rows = await (_db.selectOnly(_db.mediaItems)
          ..addColumns([_db.mediaItems.id])
          ..where(_db.mediaItems.provider.equals(provider.id)))
        .get();
    final providerItemIds =
        rows.map((r) => r.read(_db.mediaItems.id)).whereType<String>().toSet();

    final doomed = providerItemIds
        .where((id) => !keepItemIds.contains(id))
        .toList(growable: false);
    if (doomed.isEmpty) return 0;

    return (_db.delete(_db.subtitleRefs)
          ..where((t) => t.itemId.isIn(doomed)))
        .go();
  }

  @override
  Future<void> saveScanCursor(ScanCursor cursor) async {
    await _db.into(_db.scanCursors).insertOnConflictUpdate(
          ScanCursorsCompanion.insert(
            provider: cursor.provider.id,
            rootId: cursor.rootId,
            rootPath: Value(cursor.rootPath),
            pendingDirs: Value(
              jsonEncode(cursor.pendingDirs.map((d) => d.toJson()).toList()),
            ),
            currentDir: Value(
              cursor.currentDir == null
                  ? null
                  : jsonEncode(cursor.currentDir!.toJson()),
            ),
            currentPageToken: Value(cursor.currentPageToken),
            stage: cursor.stage.name,
            scannedDirs: Value(cursor.scannedDirs),
            scannedFiles: Value(cursor.scannedFiles),
            foundTracks: Value(cursor.foundTracks),
            totalBytes: Value(cursor.totalBytes),
            failedDirs: Value(cursor.failedDirs),
            lastError: Value(cursor.lastError),
            updatedAt: cursor.updatedAt,
          ),
        );
  }

  @override
  Future<void> markPlayed(String itemId, DateTime at) async {
    await (_db.update(_db.mediaItems)..where((t) => t.id.equals(itemId)))
        .write(MediaItemsCompanion(lastPlayedAt: Value(at)));

    // 写透到独立进度库。**顺序是先库后进度库**：库这一笔决定「最近播放」
    // 排序（用户立刻看得见），进度库那一笔决定「同步出去的是什么」。
    // 两者都不该被对方的失败带走，所以进度库的异常在这里吞掉、只记日志 ——
    // 进度是**可再生**的（下次播放会再写一遍），而排序不是。
    _progress?.recordPlayed(itemId, at);

    final item = await itemById(itemId);
    if (item == null) return;

    // ⛔ 不能只写 `item.groupKey` 那一行。归一（`mergeWorksInto`）之后
    //    `media_items.group_key` **仍指向源作品**，而用户在列表里看到的、
    //    「最近播放」筛选与排序读的都是**目标**作品那一行。只写源行的话，
    //    播一部被折叠过的片子，目标作品的 `last_played_at` 一直不动 ——
    //    表现就是「昨天看的那部片根本不进最近播放 / 排不到最前面」，
    //    而详情页里每一集的进度条却都是对的（那读的是 item 级）。
    //
    // 源行照写：撤销合并之后它要能自己站住（与 `merged_into` 保留原行的
    // 设计一致）。目标行只前进不后退：一次较旧的回填不该把更晚的播放顶掉。
    await _setWorkPlayed(item.groupKey, at);
    final targetKey = await _mergedTargetOf(item.groupKey);
    if (targetKey != null && targetKey != item.groupKey) {
      await _setWorkPlayed(targetKey, at, onlyForward: true);
    }
  }

  /// 把 [key] 那一部作品的 `last_played_at` 写到 [at]。
  ///
  /// [onlyForward] 为真时只前进（目标作品可能已经被更晚的一次播放写过）。
  /// 作品行不存在时静默跳过 —— 播放中「移除整部」是允许的，那里不该抛。
  Future<void> _setWorkPlayed(
    String key,
    DateTime at, {
    bool onlyForward = false,
  }) async {
    final t = _db.mediaWorks;
    if (onlyForward) {
      final row = await (_db.selectOnly(t)
            ..addColumns([t.lastPlayedAt])
            ..where(t.key.equals(key))
            ..limit(1))
          .getSingleOrNull();
      if (row == null) return;
      final old = row.read(t.lastPlayedAt);
      if (old != null && !at.isAfter(old)) return;
    }
    await (_db.update(t)..where((x) => x.key.equals(key)))
        .write(MediaWorksCompanion(lastPlayedAt: Value(at)));
  }

  /// 顺着「折叠」走一跳：若 [key] 被折进了别的作品，返回那个目标的 key；
  /// 否则返回 `null`（它自己就是列表里那一行）。
  ///
  /// 折叠不允许成链（见 `mergeWorksInto`），所以一跳就够。
  Future<String?> _mergedTargetOf(String key) async {
    final t = _db.mediaWorks;
    final row = await (_db.selectOnly(t)
          ..addColumns([t.mergedInto])
          ..where(t.key.equals(key))
          ..limit(1))
        .getSingleOrNull();
    final target = row?.read(t.mergedInto);
    return (target == null || target.isEmpty) ? null : target;
  }

  @override
  Future<void> saveResumePosition(String itemId, Duration? position) async {
    // 零 / 负位置与「没有」是同一件事：写 0 只会让 `resumePositions` 里多出
    // 一个恒假的值，而 NULL 才是这一列真正的「没存过」。
    final ms = (position == null || position <= Duration.zero)
        ? null
        : position.inMilliseconds;
    await (_db.update(_db.mediaItems)..where((t) => t.id.equals(itemId)))
        .write(MediaItemsCompanion(resumePositionMs: Value(ms)));

    // 写透到独立进度库。口径与这里**逐字一致**（`null` / `<= 0` 都记成
    // 「没有可续的点」，不写 0）—— 两处判据一旦不同，「哪一边赢」就会
    // 随写入顺序变。见类文档。
    _progress?.recordResume(itemId, ms);
  }

  @override
  Future<void> saveMaxPosition(String itemId, Duration position) async {
    // 零 / 负位置是**无操作**，不是「写 0」：这一列的意思是「看过的最远
    // 位置」，写 0 等于把一次「播了 0 秒」当成绩录下来 —— 而它只增不减，
    // 那一行就再也回不到「没看过」了。
    if (position <= Duration.zero) return;

    // 只增不减必须由**一条**语句保证。若拆成「先读旧值、再比、再写」，两次
    // 落库并发（内置页每 10 秒一次 tick，换条 / 关窗时还可能补一次）就会
    // 让较小的那个后写、把进度条往回拉。
    //
    // `max(a, b)` 是 SQLite 的多参数标量函数（不是聚合），配合 `COALESCE`
    // 把 NULL 当 0 处理 —— 老行升级后这一列可能仍是 NULL（从没播过的）。
    // ⚠️ 参数是**原始值**（`List<Object?>`），不是 `Variable`：drift 的
    // `customStatement` 自己负责绑定，塞 `Variable` 进去会在执行时抛
    // 「Allowed parameters must either be null or bool, int, num, String…」。
    await _db.customStatement(
      'UPDATE media_items SET max_position_ms = max(COALESCE(max_position_ms, 0), ?) '
      'WHERE id = ?',
      <Object?>[position.inMilliseconds, itemId],
    );

    // 写透到独立进度库。`recordMax` 自己也是「只增不减」，与上面那条 SQL
    // 同一语义 —— 两处判据必须一样，否则「哪一边赢」会随写入顺序变。
    _progress?.recordMax(itemId, position.inMilliseconds);
  }

  @override
  Future<int> clearPlaybackProgress(
    Iterable<String> itemIds, {
    bool clearPlayed = true,
  }) async {
    final ids = itemIds.where((id) => id.isNotEmpty).toSet().toList(growable: false);
    if (ids.isEmpty) return 0;

    // 1. **先写独立进度库的墓碑并落盘**。它是真源，也是下一轮同步的判据：
    //    先清投影再写墓碑的话，万一中途失败，下一轮会按「库里没有进度」
    //    播种，把网盘上的旧进度合回来。
    final store = _progress;
    if (store != null) {
      store.clearItems(ids, clearPlayed: clearPlayed);
      await store.flush();
    }

    // 2. 清投影列。`Value.absent()` = 这一列不动（保留已看标记）。
    await _db.transaction(() async {
      for (final chunk in _chunkedList(ids, _sqlChunk)) {
        await (_db.update(_db.mediaItems)
              ..where((t) => t.id.isIn(chunk)))
            .write(MediaItemsCompanion(
          resumePositionMs: const Value(null),
          maxPositionMs: const Value(null),
          lastPlayedAt:
              clearPlayed ? const Value(null) : const Value.absent(),
        ));
      }

      // 3. 「最近播放」是 `media_works.last_played_at` 的冗余列。清掉已看
      //    标记之后必须重算，否则海报墙里这部剧还挂在原来的时间点上。
      //    ⛔ 这里**不能**用 `COALESCE(..., last_played_at)` 兜底 —— 清除
      //    的语义就是允许它变空。
      if (clearPlayed) {
        await _db.customStatement('''
          UPDATE media_works SET last_played_at = (
            SELECT MAX(mi.last_played_at) FROM media_items mi
            WHERE mi.group_key = media_works.key
               OR mi.group_key IN (
                 SELECT s.key FROM media_works s
                 WHERE s.merged_into = media_works.key
               )
          )
        ''');
      }
    });

    return ids.length;
  }

  @override
  Future<void> saveDurationIfMissing(String itemId, Duration duration) async {
    // 零 / 负数是「不知道」，不是「时长 0 秒」。写成 0 会让进度条的分母
    // 判定从「缺失」变成「有值」，从而画出 `x / 0` 这种越界比例。
    if (duration <= Duration.zero) return;

    // 「只在还没有时写」必须由**一条**语句保证，理由与 `saveMaxPosition`
    // 的 `max()` 相同：先读后写会让两次并发回报互相覆盖。
    //
    // `duration_ms <= 0` 也要算「还没有」—— 老库里可能有写成 0 的行
    // （那不是「零长度文件」，而是「当时不知道」）。
    await _db.customStatement(
      'UPDATE media_items SET duration_ms = ? '
      'WHERE id = ? AND (duration_ms IS NULL OR duration_ms <= 0)',
      <Object?>[duration.inMilliseconds, itemId],
    );

    // ⛔ 这里**不写进度库**：时长是文件元数据，不是播放进度。
    //    `playback_progress.json` 的契约里没有它，也不该为它加一项。
  }

  @override
  Future<int> applyProgressSnapshot(ProgressBook book) async {
    if (book.isEmpty) return 0;

    // 1. 先读回这些 id 的**当前投影值**，在 Dart 侧算差集。
    //
    // ⛔ 不能对每一条都无条件 UPDATE：这个方法在每次启动、每次扫描入库之后
    //    都会跑，而绝大多数时候**没有任何变化**。几千条无条件 UPDATE 会在
    //    启动路径上多出几百毫秒的写入，并且把整张表的页全部标脏。
    final ids = book.items.keys.toList(growable: false);
    final current = <String, List<int?>>{};
    for (final chunk in _chunkedList(ids, _sqlChunk)) {
      final rows = await (_db.selectOnly(_db.mediaItems)
            ..addColumns([
              _db.mediaItems.id,
              _db.mediaItems.resumePositionMs,
              _db.mediaItems.maxPositionMs,
              _db.mediaItems.lastPlayedAt,
            ])
            ..where(_db.mediaItems.id.isIn(chunk)))
          .get();
      for (final r in rows) {
        final id = r.read(_db.mediaItems.id);
        if (id == null) continue;
        current[id] = [
          r.read(_db.mediaItems.resumePositionMs),
          r.read(_db.mediaItems.maxPositionMs),
          // ⚠️ 换算成**毫秒**再比：`DateTimeColumn` 落盘是 Unix **秒**，
          //    drift 读回来是 `DateTime`。直接用 `DateTime` 比会引入一次
          //    「本地时区 → 毫秒」的往返，而它对本文件里的判据毫无意义。
          r.read(_db.mediaItems.lastPlayedAt)?.millisecondsSinceEpoch,
        ];
      }
    }

    var changed = 0;
    var playedCleared = false;
    await _db.transaction(() async {
      for (final e in book.items.entries) {
        final have = current[e.key];
        // 库里没有这一行 → 没有落点。**不新建行**：进度不决定一条媒体项
        // 存不存在，那是扫描的事。
        if (have == null) continue;

        final entry = e.value;
        final wantResume =
            (entry.resumeMs == null || entry.resumeMs! <= 0)
                ? null
                : entry.resumeMs;
        final wantMax =
            (entry.maxMs == null || entry.maxMs! <= 0) ? null : entry.maxMs;

        final haveResume = have[0];
        final haveMax = have[1];
        // 历史最大位置是**只增不减**的：真源里那份可能反而更小（比如这条
        // 进度是另一台机器更早写的），此时保留库里的较大值。
        //
        // ⛔ 墓碑例外：用户主动清除时，真源说「没有」就是没有。这里若还按
        //    「只增不减」保留旧值，进度条会清不掉（`ProgressEntry` 的
        //    合并规则里也专门给墓碑让了路）。
        final nextMax = entry.isCleared
            ? wantMax
            : ((haveMax != null && (wantMax == null || haveMax >= wantMax))
                ? haveMax
                : wantMax);

        final playedSec = entry.playedAtSec;
        final havePlayedMs = have[2];
        final wantPlayedMs = playedSec == null ? null : playedSec * 1000;
        // 已读回执同样只前进；墓碑的「清已看」分支才允许置空。
        // ⛔ `clearPlayed: false` 的墓碑会保留已读，此时仍要取两边较大值
        //    （本机可能没播过、只有远程有已读时间）。
        final nextPlayedMs = entry.isCleared
            ? (entry.clearedKeepsPlayed
                ? (havePlayedMs == null
                    ? wantPlayedMs
                    : ((wantPlayedMs == null || havePlayedMs >= wantPlayedMs)
                        ? havePlayedMs
                        : wantPlayedMs))
                : null)
            : ((havePlayedMs != null &&
                    (wantPlayedMs == null || havePlayedMs >= wantPlayedMs))
                ? havePlayedMs
                : wantPlayedMs);
        if (entry.isCleared &&
            !entry.clearedKeepsPlayed &&
            havePlayedMs != null) {
          playedCleared = true;
        }

        if (haveResume == wantResume &&
            haveMax == nextMax &&
            havePlayedMs == nextPlayedMs) {
          continue; // 这一条本来就一致 —— 不写。
        }

        await (_db.update(_db.mediaItems)..where((t) => t.id.equals(e.key)))
            .write(MediaItemsCompanion(
          resumePositionMs: Value(wantResume),
          maxPositionMs: Value(nextMax),
          lastPlayedAt: Value(
            nextPlayedMs == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(nextPlayedMs),
          ),
        ));
        changed++;
      }

      // 2. 作品行上的 `last_played_at` 是**冗余列**（「最近播放」那一栏
      //    筛的就是它）。回填完媒体项之后必须重算一次，否则「清空索引库 →
      //    重扫 → 回填」之后作品级的时间戳还是空的，海报墙的「最近播放」
      //    会一直是空的 —— 而详情页里每集的进度条却是对的，看起来像两套数据。
      //
      //    只按**已有值**重算（`COALESCE` 兜底保留旧值），不发明时间。
      //    ⛔ 但清除「已看」标记时必须允许它变空：墓碑把某些集的
      //    `last_played_at` 置 NULL 之后，作品行不该继续挂着旧时间。
      //
      //    ⛔ 必须**穿透折叠**：归一不改 `media_items.group_key`，被折走的
      //    那些文件仍挂在源作品名下。只算自己名下的文件的话，从另一台设备
      //    同步回来的播放记录永远落不到目标行上 —— 与 `markPlayed` 漏写
      //    目标行是同一类问题（「最近播放」里少一部，别处全对）。
      if (changed > 0) {
        await _db.customStatement(playedCleared
            ? '''
          UPDATE media_works SET last_played_at = (
            SELECT MAX(mi.last_played_at) FROM media_items mi
            WHERE mi.group_key = media_works.key
               OR mi.group_key IN (
                 SELECT s.key FROM media_works s
                 WHERE s.merged_into = media_works.key
               )
          )
        '''
            : '''
          UPDATE media_works SET last_played_at = COALESCE((
            SELECT MAX(mi.last_played_at) FROM media_items mi
            WHERE mi.group_key = media_works.key
               OR mi.group_key IN (
                 SELECT s.key FROM media_works s
                 WHERE s.merged_into = media_works.key
               )
          ), last_played_at)
        ''');
      }
    });

    if (changed > 0) {
      diag.info('进度', '进度回填：更新 $changed 条媒体项（共 ${book.length} 条待查）');
    }
    return changed;
  }

  @override
  Future<ProgressBook> progressSnapshot() async {
    final out = ProgressBook();
    // 只取「三列里有任意一列非空」的行 —— 绝大多数行三列全空（从没播过），
    // 把它们也读出来等于白物化整张表。
    final rows = await (_db.selectOnly(_db.mediaItems)
          ..addColumns([
            _db.mediaItems.id,
            _db.mediaItems.resumePositionMs,
            _db.mediaItems.maxPositionMs,
            _db.mediaItems.lastPlayedAt,
          ])
          ..where(_db.mediaItems.resumePositionMs.isNotNull() |
              _db.mediaItems.maxPositionMs.isNotNull() |
              _db.mediaItems.lastPlayedAt.isNotNull()))
        .get();

    for (final r in rows) {
      final id = r.read(_db.mediaItems.id);
      if (id == null) continue;
      final playedMs =
          r.read(_db.mediaItems.lastPlayedAt)?.millisecondsSinceEpoch;
      final playedSec = playedMs == null ? null : playedMs ~/ 1000;
      out.items[id] = ProgressEntry(
        resumeMs: r.read(_db.mediaItems.resumePositionMs),
        maxMs: r.read(_db.mediaItems.maxPositionMs),
        playedAtSec: playedSec,
        // 没有播放时间就没有合并依据 —— 记 0，让它输给任何有依据的记录。
        updatedAtSec: playedSec ?? 0,
      );
    }
    return out;
  }

  @override
  Future<ProgressBook> skipMarkerSnapshot() async {
    final out = ProgressBook();
    // 只取「两组里有任意一列非空」的行 —— 绝大多数作品从没标过也没学过，
    // 全读出来等于白物化整张表（与 `progressSnapshot` 同一条）。
    final rows = await (_db.selectOnly(_db.mediaWorks)
          ..addColumns([
            _db.mediaWorks.key,
            _db.mediaWorks.introStartMs,
            _db.mediaWorks.introEndMs,
            _db.mediaWorks.outroOffsetMs,
            _db.mediaWorks.learnedIntroStartMs,
            _db.mediaWorks.learnedIntroEndMs,
            _db.mediaWorks.learnedOutroOffsetMs,
            _db.mediaWorks.learnedSamples,
            _db.mediaWorks.learnedAt,
          ])
          ..where(_db.mediaWorks.introStartMs.isNotNull() |
              _db.mediaWorks.introEndMs.isNotNull() |
              _db.mediaWorks.outroOffsetMs.isNotNull() |
              _db.mediaWorks.learnedIntroEndMs.isNotNull() |
              _db.mediaWorks.learnedOutroOffsetMs.isNotNull()))
        .get();

    for (final r in rows) {
      final key = r.read(_db.mediaWorks.key);
      if (key == null || key.isEmpty) continue;
      final learnedMs =
          r.read(_db.mediaWorks.learnedAt)?.millisecondsSinceEpoch;
      final entry = WorkSkipEntry(
        introStartMs: r.read(_db.mediaWorks.introStartMs),
        introEndMs: r.read(_db.mediaWorks.introEndMs),
        outroOffsetMs: r.read(_db.mediaWorks.outroOffsetMs),
        // ⛔ 手标组**没有**时刻可依 —— `media_works` 上根本没有「手标时刻」
        //    这一列（只有学习那条路有 `learned_at`）。记 0 的语义是「有内容、
        //    但没有时间依据」，合并时必输给任何带时间戳的一组。详见
        //    `MediaRepository.skipMarkerSnapshot` 与 `WorkSkipEntry.fromJson`。
        manualUpdatedAtSec: 0,
        learnedIntroStartMs: r.read(_db.mediaWorks.learnedIntroStartMs),
        learnedIntroEndMs: r.read(_db.mediaWorks.learnedIntroEndMs),
        learnedOutroOffsetMs: r.read(_db.mediaWorks.learnedOutroOffsetMs),
        // `learned_samples` 是 `NOT NULL DEFAULT 0` 的列，但 drift 在
        // `selectOnly` 上 `read` 回来仍是 `int?` —— 兜成 0，不会丢信息。
        learnedSamples: r.read(_db.mediaWorks.learnedSamples) ?? 0,
        // 学习组有真时刻，可以直接参与 LWW（与 `progressSnapshot` 取
        // `last_played_at` 是同一个道理）。
        learnedUpdatedAtSec: learnedMs == null ? 0 : learnedMs ~/ 1000,
      );
      if (entry.isEmpty) continue;
      out.putSkip(key, entry);
    }
    return out;
  }

  @override
  Future<int> applySkipMarkerSnapshot(ProgressBook book) async {
    if (book.works.isEmpty) return 0;

    // 1. 先读回这些 key 的**当前列值**，在 Dart 侧算差集。
    //    ⛔ 不能无条件 UPDATE：这个方法每次启动 / 每次同步 / 每次扫描入库
    //       之后都会跑，而绝大多数时候**没有任何变化**。
    final keys = book.works.keys.toList(growable: false);
    final current = <String, List<int?>>{};
    for (final chunk in _chunkedList(keys, _sqlChunk)) {
      final rows = await (_db.selectOnly(_db.mediaWorks)
            ..addColumns([
              _db.mediaWorks.key,
              _db.mediaWorks.introStartMs,
              _db.mediaWorks.introEndMs,
              _db.mediaWorks.outroOffsetMs,
              _db.mediaWorks.learnedIntroStartMs,
              _db.mediaWorks.learnedIntroEndMs,
              _db.mediaWorks.learnedOutroOffsetMs,
              _db.mediaWorks.learnedSamples,
              _db.mediaWorks.learnedAt,
            ])
            ..where(_db.mediaWorks.key.isIn(chunk)))
          .get();
      for (final r in rows) {
        final key = r.read(_db.mediaWorks.key);
        if (key == null) continue;
        current[key] = [
          r.read(_db.mediaWorks.introStartMs),
          r.read(_db.mediaWorks.introEndMs),
          r.read(_db.mediaWorks.outroOffsetMs),
          r.read(_db.mediaWorks.learnedIntroStartMs),
          r.read(_db.mediaWorks.learnedIntroEndMs),
          r.read(_db.mediaWorks.learnedOutroOffsetMs),
          r.read(_db.mediaWorks.learnedSamples),
          // ⚠️ 换算成**毫秒**再比：`DateTimeColumn` 落盘是 Unix **秒**
          //    （与 `applyProgressSnapshot` 里同一处注意点）。
          r.read(_db.mediaWorks.learnedAt)?.millisecondsSinceEpoch,
        ];
      }
    }

    var changed = 0;
    await _db.transaction(() async {
      for (final e in book.works.entries) {
        final have = current[e.key];
        // 库里没有这部作品 → 没有落点。**不新建行**：片头标记不决定
        // 一部作品存不存在，那是扫描的事。
        if (have == null) continue;
        final entry = e.value;

        // 2. ⛔ 只写「有内容」的那一组 —— 哪一组没内容就**原样保留**库里的值。
        //
        //    与 `applyProgressSnapshot` 最大的区别：那里 `null` 就是「没有可
        //    续的点」，所以照抄；这里「书里没有手标组」可能有两种意思 ——
        //    「用户清除了」和「这台机器根本不知道」。照抄会把第二种变成
        //    静默清空。清除动作由 `ProgressStore.recordManualSkip` 写一个
        //    **非空的手标组**（三列都 `null` 但 `mu` 前进）来表达。
        final want = <int?>[
          entry.hasManual ? entry.introStartMs : have[0],
          entry.hasManual ? entry.introEndMs : have[1],
          entry.hasManual ? entry.outroOffsetMs : have[2],
          // 学习出的片头起点。旧条目（只有 `le`、没有 `li`）按 0 解释 ——
          // 那正是写入它们时的语义（见 `WorkSkipEntry.learnedIntroStartMs`）。
          entry.hasLearned
              ? (entry.learnedIntroEndMs == null
                  ? null
                  : (entry.learnedIntroStartMs ?? 0))
              : have[3],
          entry.hasLearned ? entry.learnedIntroEndMs : have[4],
          entry.hasLearned ? entry.learnedOutroOffsetMs : have[5],
          entry.hasLearned ? entry.learnedSamples : have[6],
          // `learned_at` 取进度文件里的 `lu`；它是 0（手改的 JSON）时保留
          // 库里原有的时刻 —— 把时刻写没了，下一次播种就再也排不出先后。
          entry.hasLearned
              ? (entry.learnedUpdatedAtSec > 0
                  ? entry.learnedUpdatedAtSec * 1000
                  : have[7])
              : have[7],
        ];

        var same = true;
        for (var i = 0; i < want.length; i++) {
          if (want[i] != have[i]) {
            same = false;
            break;
          }
        }
        if (same) continue; // 本来就一致 —— 不写。

        await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(e.key)))
            .write(MediaWorksCompanion(
          introStartMs: Value(want[0]),
          introEndMs: Value(want[1]),
          outroOffsetMs: Value(want[2]),
          learnedIntroStartMs: Value(want[3]),
          learnedIntroEndMs: Value(want[4]),
          learnedOutroOffsetMs: Value(want[5]),
          learnedSamples: Value(want[6] ?? 0),
          learnedAt: Value(
            want[7] == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(want[7]!),
          ),
          // ⛔ 不写 `updated_at`：它参与媒体库同步判据（`libraryModifiedAt`），
          //    被一次回填扰动会让「标个片头」变成「上传一整份备份」。
          //    与 `saveLearnedSkip` / `clearLearnedSkip` 逐字同一条。
        ));
        changed++;
      }
    });

    if (changed > 0) {
      diag.info('进度', '片头/片尾回填：更新 $changed 部作品（共 ${book.workCount} 条待查）');
    }
    return changed;
  }

  @override
  Future<PlaybackPreference?> playbackPreferenceFor(
    String itemId, {
    String? groupKey,
  }) async {
    // 第一级：本文件。`isEmpty` 的行按「没记过」处理，落到第二级去 ——
    // 这一列有 `DEFAULT '{}'`，所以「有行但内容是空对象」是可能的状态
    // （比如某个未来版本写了空偏好），不该让它把同剧继承挡住。
    final own = await (_db.select(_db.playbackPrefs)
          ..where((t) => t.itemId.equals(itemId))
          ..limit(1))
        .getSingleOrNull();
    final parsedOwn = own == null
        ? null
        : PlaybackPreference.fromJsonString(own.prefs);
    if (parsedOwn != null && !parsedOwn.isEmpty) return parsedOwn;

    final key = groupKey;
    if (key == null || key.isEmpty) return null;

    // 第二级：同一部作品里**最近改过**的那一条。
    //
    // ⚠️ 排序必须在 SQL 里做（`ORDER BY updated_at DESC LIMIT 1`）而不是取
    // 回来在 Dart 里挑：一部剧 24 集，取回来再挑就是 24 次 JSON 解析，
    // 而这段代码在**每次打开播放页**的热路径上。
    final rows = await (_db.select(_db.playbackPrefs)
          ..where((t) => t.groupKey.equals(key) & t.itemId.equals(itemId).not())
          ..orderBy([(t) => OrderingTerm.desc(t.updatedAt)])
          ..limit(8))
        .get();
    for (final row in rows) {
      final parsed = PlaybackPreference.fromJsonString(row.prefs);
      if (parsed != null && !parsed.isEmpty) return parsed;
    }
    return null;
  }

  @override
  Future<void> savePlaybackPreference(
    String itemId,
    String groupKey,
    PlaybackPreference preference,
  ) async {
    await _db.into(_db.playbackPrefs).insertOnConflictUpdate(
          PlaybackPrefsCompanion(
            itemId: Value(itemId),
            groupKey: Value(groupKey),
            prefs: Value(preference.toJsonString()),
            updatedAt: Value(DateTime.now()),
          ),
        );
  }

  @override
  Future<void> setWorkCategory(String key, MediaCategory? category) async {
    if (category != null) {
      await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
        MediaWorksCompanion(
          category: Value(category.name),
          categoryManual: const Value(true),
          updatedAt: Value(DateTime.now()),
        ),
      );
      return;
    }

    // 恢复自动判定：先把这部作品读出来，按当前规则重算一次分类。
    //
    // 走 `workByKey`（而非只 select 三列）是有意的：重算需要 kind / title /
    // genres，而这三列的解码口径已经封在 `_toWork` / `_stringList` 里，
    // 在这里再抄一份解析逻辑迟早会漂移。
    final work = await workByKey(key);
    if (work == null) return;

    final recomputed = MediaCategoryGuesser.guessFromWork(
      kind: work.kind,
      title: work.title,
      genres: work.genres,
    );
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      MediaWorksCompanion(
        category: Value(recomputed.name),
        categoryManual: const Value(false),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  @override
  Future<void> setWorkGenres(String key, List<String>? genres) async {
    if (genres == null) {
      // 恢复自动：只清手动标记，类型本身留着（下次刮削会覆盖它）。
      await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
        MediaWorksCompanion(
          genresManual: const Value(false),
          updatedAt: Value(DateTime.now()),
        ),
      );
      return;
    }

    // 分类要跟着新类型走 —— 否则会留下「类型写着『动画』、分类还是『电影』」
    // 这种自相矛盾的行。`fromGenres` 给不出结论时（科幻 / 剧情这类不改变
    // 栏目）保留原分类，与 `WorkScraper._categoryFor` 是同一套口径。
    final work = await workByKey(key);
    if (work == null) return;

    final newCategory = work.categoryManual
        ? work.category
        : (MediaCategoryGuesser.fromGenres(genres) ?? work.category);

    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      MediaWorksCompanion(
        genres: Value(jsonEncode(genres)),
        genresManual: const Value(true),
        category: Value(newCategory.name),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// 读回一部作品当前的**手标三列**。
  ///
  /// 「只改片头起点」这类操作必须先把另外两列读回来 —— 手标在进度文件里是
  /// **一整组**（[WorkSkipEntry] 的手标组，LWW 按组判胜负），只传一半进去
  /// 等于把另外两列写成 `null`。
  Future<(int?, int?, int?)> _manualSkip(String key) async {
    final row = await (_db.selectOnly(_db.mediaWorks)
          ..addColumns([
            _db.mediaWorks.introStartMs,
            _db.mediaWorks.introEndMs,
            _db.mediaWorks.outroOffsetMs,
          ])
          ..where(_db.mediaWorks.key.equals(key))
          ..limit(1))
        .getSingleOrNull();
    if (row == null) return (null, null, null);
    return (
      row.read(_db.mediaWorks.introStartMs),
      row.read(_db.mediaWorks.introEndMs),
      row.read(_db.mediaWorks.outroOffsetMs),
    );
  }

  @override
  Future<void> setWorkIntroStart(String key, int startMs) async {
    final cur = await _manualSkip(key);
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      MediaWorksCompanion(
        introStartMs: Value(startMs),
        updatedAt: Value(DateTime.now()),
      ),
    );
    // ⛔ 真源是**进度文件**，不是这三列。只写库的话这一次手标永远到不了
    //    别的设备：`.ccbak` 备份包里没有进度文件，片头 / 片尾走的是
    //    `ProgressSyncService` 那条独立通道（见 `WorkSkipEntry` 的类文档）。
    _progress?.recordManualSkip(
      key,
      introStartMs: startMs,
      introEndMs: cur.$2,
      outroOffsetMs: cur.$3,
    );
  }

  @override
  Future<void> setWorkIntroEnd(String key, int endMs) async {
    final cur = await _manualSkip(key);
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      MediaWorksCompanion(
        introEndMs: Value(endMs),
        updatedAt: Value(DateTime.now()),
      ),
    );
    _progress?.recordManualSkip(
      key,
      introStartMs: cur.$1,
      introEndMs: endMs,
      outroOffsetMs: cur.$3,
    );
  }

  @override
  Future<void> setWorkOutroOffset(String key, int offsetMs) async {
    final cur = await _manualSkip(key);
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      MediaWorksCompanion(
        // ⛔ 与 `ProgressStore._positive` 同一口径：0 秒的片尾没有意义。
        outroOffsetMs: Value(offsetMs <= 0 ? null : offsetMs),
        updatedAt: Value(DateTime.now()),
      ),
    );
    _progress?.recordManualSkip(
      key,
      introStartMs: cur.$1,
      introEndMs: cur.$2,
      outroOffsetMs: offsetMs,
    );
  }

  @override
  Future<void> clearWorkIntroRange(String key) async {
    // ⚠️ 必须**直接写 `Value(null)`**，不能走 `MediaWork.copyWith`。
    //
    // `copyWith` 的 `??` 把 `null` 当成「这个字段不改」，所以
    // `copyWith(introStartMs: null)` 返回的对象里旧值还在 —— 用它来「取消
    // 片头标记」会**静默失败**，界面上按钮点了、提示也弹了，重新打开
    // 播放器照样跳。`unmergeWorks` 里那条 `mergedInto: Value(null)` 是
    // 同一个坑的第一次踩踏。
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      const MediaWorksCompanion(
        introStartMs: Value(null),
        introEndMs: Value(null),
        // v19：片尾偏移是同一组，必须一起清（理由见接口文档）。
        outroOffsetMs: Value(null),
        // 注意这里没写 `updatedAt`：`const` 构造里塞不了 `DateTime.now()`，
        // 而这一列的语义是「作品元数据变了没有」，清一个播放偏好不算 ——
        // 写它还会把「最近修改」排序搅乱。
      ),
    );
    // 进度文件里记一个**空的手标组**：三列都 `null`，但 `mu` 前进了 ——
    // 这才是「清除」这件事能在 LWW 里赢过旧值的表达方式（整组替换）。
    _progress?.recordManualSkip(key);
  }

  // -------------------------------------------------------------------
  // 片头 / 片尾的自动学习（schema v18）
  // -------------------------------------------------------------------
  //
  // ⛔⛔ 两个写方法**都不写 `media_works.updated_at`**。
  //
  // 学习是**播放的副产品**，不是「媒体库内容变了」。写它有两个立刻能撞上的
  // 后果（与追剧的自动检查、播放进度被摘掉是同一条理由）：
  //
  //   1. `libraryModifiedAt()` = `MAX(media_works.updated_at)` ∪
  //      `MAX(media_items.first_seen_at)` —— 每看一集就把它往前推一次，
  //      于是本机永远「看起来更新」，下一次同步无条件上传，
  //      把另一台设备刚扫好的库盖掉；
  //   2. 「最近修改」排序会被播放行为搅乱：看一集老片子，它就浮到最前面。
  //
  // ⛔ 样本表（`skip_samples`）同理**不在 `libraryModifiedAt()` 的算式里**
  //    （那个算式是显式 SQL，本来就不含它）。

  @override
  Future<void> addSkipSample(SkipSample sample) async {
    await _db.into(_db.skipSamples).insertOnConflictUpdate(
          SkipSamplesCompanion.insert(
            id: sample.id,
            itemId: sample.itemId,
            workKey: sample.workKey,
            kind: sample.kind.name,
            anchorMs: sample.anchor.inMilliseconds,
            // 片头样本的跳转起点。片尾没有「起点」这个概念，写 NULL
            // （与旧版片头样本的 NULL 语义互不干扰：片头读 `from_ms`，
            // 片尾读 `offset_ms`）。
            fromMs: Value(
              sample.kind == SkipKind.intro
                  ? sample.from?.inMilliseconds
                  : null,
            ),
            durationMs: sample.duration.inMilliseconds,
            // ⚠️ 只有片尾写 offset：片头样本的 offset 恒等于片长，
            //    是个没有信息量的数（而且片长各集不同，存了反而误导）。
            offsetMs: Value(
              sample.kind == SkipKind.outro
                  ? sample.offset.inMilliseconds
                  : null,
            ),
            negative: Value(sample.negative),
            device: Value(sample.device),
            createdAt: sample.createdAt,
          ),
        );
  }

  @override
  Future<List<SkipSample>> skipSamplesForWork(String workKey) async {
    final rows = await (_db.select(_db.skipSamples)
          ..where((t) => t.workKey.equals(workKey)))
        .get();
    final out = <SkipSample>[];
    for (final row in rows) {
      final sample = _toSkipSample(row);
      // 认不出来的 `kind` 当没有 —— 猜一个（比如默认成片头）会污染聚合，
      // 而聚合的结果会直接驱动自动跳转。
      if (sample != null) out.add(sample);
    }
    return out;
  }

  @override
  Future<void> saveLearnedSkip(
    String key,
    SkipLearningOutcome outcome, {
    DateTime? now,
  }) async {
    // ⛔ 什么都没学出来时**什么都不做** —— 保留上一次的结论。
    //    样本是累积的，「样本够、这次却没学出来」只可能是新样本把散布
    //    撑爆了；那时清掉已有的好结论，用户看到的是「本来跳得好好的，
    //    看了一集之后突然不跳了」。想清除只能用 `clearLearnedSkip`。
    if (outcome.isEmpty) return;

    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      MediaWorksCompanion(
        // ⚠️ 必须**直接写 `Value(null)`**，不能借道
        //    `MediaWork.withLearnedSkip`（那个是给内存实现用的）。
        //    这里逐列写死，「这次只学出片尾」才会真的把上一次学错的片头
        //    清掉 —— `copyWith` 的 `??` 把 `null` 当「不改」，清不掉。
        learnedIntroStartMs: Value(outcome.intro?.start.inMilliseconds),
        learnedIntroEndMs: Value(outcome.intro?.end.inMilliseconds),
        learnedOutroOffsetMs: Value(outcome.outro?.offset.inMilliseconds),
        learnedSamples: Value(outcome.samples),
        learnedAt: Value(now ?? DateTime.now()),
        // ⛔ 不写 `updatedAt` —— 见本节开头那段。
      ),
    );
  }

  @override
  Future<void> clearLearnedSkip(String key) async {
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      const MediaWorksCompanion(
        learnedIntroStartMs: Value(null),
        learnedIntroEndMs: Value(null),
        learnedOutroOffsetMs: Value(null),
        learnedSamples: Value(0),
        learnedAt: Value(null),
        // 同 `clearWorkIntroRange`：不写 `updatedAt`。
      ),
    );
    // ⛔⛔ 进度文件里也要记一个**空的学习组**（`lu` 前进）。
    //
    // 少了这一句的后果不是「清除不彻底」，而是「**清除了又自己回来**」：
    // 进度库内存里还留着上一轮播种进来的学习结论（`hasLearned == true`），
    // 而 `applySkipMarkerSnapshot` 只写「有内容」的那一组 —— 于是下一次
    // 同步（每 30 分钟一次 / 启动时）会把它**原样写回 `media_works`**，
    // 而界面上刚才明明写着「已清除」。用户看到的是「这个功能清除不掉」。
    //
    // 与 Android 端 `LibraryDb.clearLearnedSkip` 逐字同一条（那边一直有）。
    _progress?.recordLearnedSkip(
      key,
      introStartMs: null,
      introEndMs: null,
      outroOffsetMs: null,
      samples: 0,
    );
  }

  @override
  Future<void> markSkipSampleNegative(String sampleId) async {
    await (_db.update(_db.skipSamples)..where((t) => t.id.equals(sampleId)))
        .write(const SkipSamplesCompanion(negative: Value(true)));
  }

  /// 样本行 → 领域实体。`kind` 认不出来返回 `null`。
  SkipSample? _toSkipSample(SkipSampleRow row) {
    final kind = SkipKind.parse(row.kind);
    if (kind == null) return null;
    return SkipSample(
      id: row.id,
      itemId: row.itemId,
      workKey: row.workKey,
      kind: kind,
      anchor: Duration(milliseconds: row.anchorMs),
      // `NULL` = 旧样本（语义为从 0 开始）。只对片头有意义。
      from: row.fromMs == null
          ? null
          : Duration(milliseconds: row.fromMs!),
      duration: Duration(milliseconds: row.durationMs),
      negative: row.negative,
      device: row.device,
      createdAt: row.createdAt,
    );
  }

  // -------------------------------------------------------------------
  // 追剧 / 更新提醒（schema v17）
  // -------------------------------------------------------------------

  @override
  Future<void> setFollowed(String key, bool followed, {DateTime? now}) async {
    final ts = now ?? DateTime.now();
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key))).write(
      followed
          // 开启：**两条水位线一起建立**（理由见接口文档）。
          //
          // `followStartedAt = now` 这一条尤其重要：它让「此刻之前入库的集」
          // 全部落在水位线**左边**，于是 `isNewSinceFollow` 对它们返回 false ——
          // 用户刚看完 12 集才开的追剧，不会看到 12 个 NEW 标签。
          ? MediaWorksCompanion(
              followed: const Value(true),
              followStartedAt: Value(ts),
              followCheckedAt: Value(ts),
              newItemCount: const Value(0),
              // ⛔ 这一列**要**写。开关追剧是用户的显式动作 = 真实内容变更，
              // 该跨端同步 —— 否则「电脑上追了这部，电视上打开没有」。
              // （与 `applyFollowCheck` / `setFollowNewItemCount` 恰好相反。）
              updatedAt: Value(ts),
            )
          // 关闭：四列一起清回默认。⛔ 清 `followStartedAt` 是**有意**的 ——
          // 关掉再打开 = 「重新开始追」，之前的 NEW 标签全部作废。
          : MediaWorksCompanion(
              followed: const Value(false),
              followStartedAt: const Value(null),
              followCheckedAt: const Value(null),
              newItemCount: const Value(0),
              updatedAt: Value(ts),
            ),
    );
  }

  @override
  Future<void> setFollowNewItemCount(String key, int count) async {
    // ⛔ 三件事都不能做，每一件都有具体后果：
    //
    //   * 不动 `followStartedAt` —— 剧集行的 NEW 标签靠它，动了的话
    //     「哪几集是新的、我还没看」会跟着角标一起消失；
    //   * 不动 `followCheckedAt` —— 那是水位线，动它会让下一次检查把
    //     同一批新集重数一遍；
    //   * 不动 `updatedAt` —— 它参与同步判据 `libraryModifiedAt`，
    //     写它会让本机永远「看起来更新」，下次同步无条件上传、
    //     把另一台设备的播放进度盖掉。
    //
    // 用 `const MediaWorksCompanion` 而不是 `MediaWork.copyWith` 走
    // `_workCompanion`：后者是**整行写**，会把上面三列一起带上。
    //
    // 只有一个 `UPDATE`、没有「先读后写」：`count` 由调用方算好
    // （`syncFollowReadCount` / 详情页），这里不重算也不累加 —— 累加是
    // `applyFollowCheck` 的事，两者口径不同（见接口文档）。
    await (_db.update(_db.mediaWorks)..where((t) => t.key.equals(key)))
        .write(MediaWorksCompanion(newItemCount: Value(count)));
  }

  @override
  Future<void> applyFollowCheck({
    required Map<String, int> increments,
    required Set<String> checkedKeys,
    required DateTime checkedAt,
  }) async {
    if (checkedKeys.isEmpty) return;

    // 先读回旧计数再写 —— 而不是 `SET new_item_count = new_item_count + ?`
    // 那样一条 SQL。理由与 `upsertWorks` 里「在 Dart 侧合并」同一条：
    // 这个数只涉及**在追的那几部**（通常个位数到几十），多一次 SELECT
    // 换来的是「增量语义在代码里看得见」，而不是藏在一条 SQL 表达式里。
    //
    // 读回之后仍在**同一个 batch**（= 一个事务）里写：中途失败时
    // 「水位线推进了、计数没加上」这种半成品状态不会落库。
    final keys = checkedKeys.toList(growable: false);
    final existing = <String, int>{};
    for (final chunk in _chunkedList(keys, _sqlChunk)) {
      final rows = await (_db.selectOnly(_db.mediaWorks)
            ..addColumns([_db.mediaWorks.key, _db.mediaWorks.newItemCount])
            ..where(_db.mediaWorks.key.isIn(chunk)))
          .get();
      for (final r in rows) {
        existing[r.read(_db.mediaWorks.key)!] =
            r.read(_db.mediaWorks.newItemCount) ?? 0;
      }
    }

    await _db.batch((b) {
      for (final key in keys) {
        final old = existing[key];
        // 行在两次查询之间被删了（用户在详情页点了「移除整部」）：
        // 跳过，不写一条 UPDATE 去影响 0 行。
        if (old == null) continue;
        final added = increments[key] ?? 0;
        b.update(
          _db.mediaWorks,
          MediaWorksCompanion(
            followCheckedAt: Value(checkedAt),
            // ⛔ **增量累加**。重算（`= 本次新增数`）会把用户刚清掉的角标
            //    又算回来 —— 用户进过一次简介页，角标却在下一次检查时复活。
            newItemCount: Value(old + added),
            // ⛔ 这里**没有** `updatedAt`，而且不能加。见接口文档第 1 条。
          ),
          where: (t) => t.key.equals(key),
        );
      }
    });
  }

  @override
  Future<List<String>> followedWorkKeys() async {
    final rows = await (_db.selectOnly(_db.mediaWorks)
          ..addColumns([_db.mediaWorks.key])
          ..where(_db.mediaWorks.followed.equals(true) &
              _db.mediaWorks.mergedInto.isNull()))
        .get();
    return rows
        .map((r) => r.read(_db.mediaWorks.key)!)
        .toList(growable: false);
  }

  @override
  Future<List<FollowDir>> dirsForWorks(List<String> keys) async {
    if (keys.isEmpty) return const [];

    final target = keys.toSet();

    // 并集口径：目标自己的 `group_key` ∪ 「被折叠进它们」的源行的 `group_key`。
    // 跨目录归一从不改写 `media_items.group_key`，所以只查目标会漏掉被折叠
    // 进来的那些文件所在的目录 —— 表现是「合并过的剧永远收不到更新提醒」，
    // 而检查日志一切正常。
    //
    // ⛔ 顺带记下「源 → 目标」的反查表：文件行上只有**源**的 `group_key`，
    //    而水位线只写在**目标**行上，所以回写时必须能把它翻译回目标。
    //    少了这张表，被折叠过的剧会「列了目录、但水位线永远不推进」——
    //    每检查一次就把同一批新集重报一次。
    final sourceToTarget = <String, String>{};
    for (final chunk in _chunkedList(keys, _sqlChunk)) {
      final rows = await (_db.selectOnly(_db.mediaWorks)
            ..addColumns([_db.mediaWorks.key, _db.mediaWorks.mergedInto])
            ..where(_db.mediaWorks.mergedInto.isIn(chunk)))
          .get();
      for (final r in rows) {
        final src = r.read(_db.mediaWorks.key);
        final dst = r.read(_db.mediaWorks.mergedInto);
        if (src == null || dst == null) continue;
        // 链式合并是不允许的（见 `MediaWorks.mergedInto` 的注释），所以一层
        // 就够。`dst` 不在目标集合里 = 折叠到一部**没在追**的作品上，
        // 它的文件不该算进任何在追作品的覆盖范围。
        if (!target.contains(dst)) continue;
        sourceToTarget[src] = dst;
      }
    }

    final all = <String>{...keys, ...sourceToTarget.keys};

    // 按 `(provider, dirId)` 去重。一部剧的 12 集通常在同一个目录里，
    // 不去重就是 12 次列目录请求，而夸克有 QPS 限制。
    //
    // ⛔ 键必须是复合的：`dir_id` 只在**同一家**网盘内唯一 —— 夸克的 `fid`
    //    与百度的 `fs_id` 是两套独立编号，撞号完全可能。只按 `dirId` 去重
    //    会把两家的目录并成一个，然后只按先出现的那家去列目录，
    //    另一家的那几部剧**永远不会被检查**，而日志上看不出任何异常。
    final dirPathByKey = <String, String>{};
    final dirMetaByKey = <String, (DriveProvider, String)>{};
    final workKeysByDir = <String, Set<String>>{};
    for (final chunk in _chunkedList(all.toList(growable: false), _sqlChunk)) {
      final rows = await (_db.selectOnly(_db.mediaItems)
            ..addColumns([
              _db.mediaItems.provider,
              _db.mediaItems.dirId,
              _db.mediaItems.dirPath,
              _db.mediaItems.groupKey,
            ])
            ..where(_db.mediaItems.groupKey.isIn(chunk)))
          .get();
      for (final r in rows) {
        final id = r.read(_db.mediaItems.dirId);
        // 空 `dir_id` 是老库 / 手改过的行的兜底值：拿它去列目录只会得到
        // 一次失败请求，跳过更干净。
        if (id == null || id.isEmpty) continue;
        final group = r.read(_db.mediaItems.groupKey);
        if (group == null) continue;
        final owner = sourceToTarget[group] ?? group;
        if (!target.contains(owner)) continue;

        final rawProvider = r.read(_db.mediaItems.provider);
        // 认不出的 provider 说明库里混进了脏数据。**跳过而不是退回夸克** ——
        // 退回会让它拿夸克的 fid 去问夸克，静默地查错网盘。
        final provider =
            rawProvider == null ? null : DriveProvider.fromId(rawProvider);
        if (provider == null) {
          diag.warn(
            '追剧',
            '媒体项的 provider 无法识别（$rawProvider），跳过目录 $id',
          );
          continue;
        }

        final key = FollowPlan.dirKey(provider, id);
        (workKeysByDir[key] ??= <String>{}).add(owner);
        dirMetaByKey[key] = (provider, id);
        dirPathByKey.putIfAbsent(
          key,
          // ⛔ 归一成带尾斜杠：`dirPath` 参与 `groupKey` 的计算，
          //    少了尾斜杠会让同一个文件在追更检查里算出**另一个**
          //    groupKey，表现是「检查完多出一部重复的作品」。
          () => drivePathWithTrailingSlash(
            r.read(_db.mediaItems.dirPath) ?? driveRootPath,
          ),
        );
      }
    }
    return [
      for (final e in dirPathByKey.entries)
        FollowDir(
          provider: dirMetaByKey[e.key]!.$1,
          dirId: dirMetaByKey[e.key]!.$2,
          dirPath: e.value,
          workKeys: workKeysByDir[e.key] ?? const <String>{},
        ),
    ];
  }

  @override
  Future<int> countUpdatedWorks() async {
    final expr = _db.mediaWorks.key.count();
    final row = await (_db.selectOnly(_db.mediaWorks)
          ..addColumns([expr])
          ..where(_db.mediaWorks.newItemCount.isBiggerThanValue(0) &
              _db.mediaWorks.mergedInto.isNull()))
        .getSingle();
    return row.read(expr) ?? 0;
  }

  @override
  Future<Map<String, int>> pendingNewItemCounts(List<String> keys) async {
    if (keys.isEmpty) return const {};

    final out = <String, int>{};
    for (final chunk in _chunkedList(keys, _sqlChunk)) {
      final marks = List.filled(chunk.length, '?').join(', ');
      // ⛔ 三段都不能省：
      //   * `IN (SELECT … merged_into = w.key)` —— 并集口径（被折叠进来的
      //     源作品名下的集不在 `group_key = w.key` 里）；
      //   * `COALESCE(follow_checked_at, follow_started_at)` —— 水位线缺了
      //     就退回追剧起点，**不要**退到 0（那会把整部剧算成新增）；
      //   * `x > NULL` 天然是 NULL、COUNT 不计入 —— 所以两个水位线都为 NULL
      //     时结果自动是 0，不需要额外分支。
      final rows = await _db.customSelect(
        'SELECT w.key AS k, ('
        '  SELECT COUNT(*) FROM media_items i '
        '   WHERE i.group_key IN ('
        '           SELECT w2.key FROM media_works w2 '
        '            WHERE w2.key = w.key OR w2.merged_into = w.key) '
        '     AND i.first_seen_at > '
        '         COALESCE(w.follow_checked_at, w.follow_started_at)'
        ') AS n '
        'FROM media_works w WHERE w.key IN ($marks)',
        variables: [for (final k in chunk) Variable<String>(k)],
        readsFrom: {_db.mediaWorks, _db.mediaItems},
      ).get();
      for (final r in rows) {
        out[r.read<String>('k')] = r.read<int>('n');
      }
    }
    return out;
  }

  // -------------------------------------------------------------------
  // 读取
  // -------------------------------------------------------------------

  @override
  Future<List<MediaWork>> listWorks({
    MediaKind? kind,
    MediaCategory? category,
    bool playedOnly = false,
    bool scrapedOnly = false,
    bool followedOnly = false,
    String? query,
    Set<int>? years,
    Set<String>? genres,
    Set<DriveProvider>? providers,
    WorkSort sort = WorkSort.recentModified,
    int limit = 200,
    int offset = 0,
  }) async {
    final q = _db.select(_db.mediaWorks);

    // 分类 / 搜索 / 「播过没有」/ 「刮过没有」/ 「在追没有」/ 「来源」走共用
    // 表达式 —— 两个计数查询要用同一份条件（理由见 `_workConditions`）。
    final base = _workConditions(
      kind: kind,
      category: category,
      playedOnly: playedOnly,
      scrapedOnly: scrapedOnly,
      followedOnly: followedOnly,
      query: query,
      providers: providers,
    );
    if (base != null) q.where((_) => base);

    // 年份：`years` 里存的是**具体年份**（2023 只匹配 2023 年上映的作品）。
    //
    // `year IS NULL` 的行（还没解析出年份）在任何年份条件下都不命中 ——
    // `IN` 对 NULL 求值为 NULL（假），这与 `InMemoryMediaRepository` 的口径
    // 一致（那边要求 `w.year != null`），也和面板上的角标一致
    // （`countWorksByYear` 不统计它们）。
    if (years != null && years.isNotEmpty) {
      q.where((t) => t.year.isIn(years));
    }

    // 类型：`genres` 列是 JSON 数组文本（`["动画","科幻"]`），
    // 所以匹配串**必须带上引号** —— `LIKE '%动画%'` 会把「动画片」也捞进来，
    // 而 `LIKE '%"动画"%'` 只在它确实是数组里一个独立元素时命中。
    //
    // 多项之间是「或」（任一命中即可）：一部片子只会有一两个类型，
    // 取交集几乎永远筛不出东西 —— 这一点写进了接口文档。
    if (genres != null && genres.isNotEmpty) {
      q.where((t) {
        Expression<bool>? any;
        for (final g in genres) {
          // 类型名里理论上不会出现引号，但真要出现（脏数据）就会把 LIKE
          // 串截断。转义成本很低，顺手做掉。
          final escaped = g.replaceAll('"', '""');
          final cond = t.genres.like('%"$escaped"%');
          any = any == null ? cond : (any | cond);
        }
        return any!;
      });
    }

    q
      // 「追剧」视图里**有更新的排最前**（`new_item_count DESC`）。
      //
      // 计数永远非负，所以这一项等价于一个布尔位「有没有更新」，而且它在
      // 相等时不影响后面的排序项 —— 有更新的按 [sort] 排，没更新的也按
      // [sort] 排，两段各自有序。
      //
      // ⛔ 这是**视图内的隐式规则**，刻意不新增一个 `WorkSort` 取值：
      //    那个枚举是两端共用的全局排序菜单口径，为一个视图加一档会让
      //    菜单里出现一个在别的栏里毫无意义的选项。
      //    与内存实现的 `hasUpdate` 优先必须同口径。
      ..orderBy(
        followedOnly
            ? [
                (t) => OrderingTerm.desc(t.newItemCount),
                ..._orderingFor(sort),
              ]
            : _orderingFor(sort),
      )
      ..limit(limit, offset: offset);

    final sw = Stopwatch()..start();
    final rows = await q.get();
    final selectMs = sw.elapsedMilliseconds;
    final out = await _withUnionStats(rows.map(_toWork).toList());

    // 这条是媒体库列表的**主查询**：切分类、切排序、敲搜索词、播完一集回到
    // 媒体库，走的都是它 —— 它的数字直接等于用户感受到的「列表卡不卡」。
    //
    // 用 `debug` 而不是 `info`：它每次筛选都跑一遍，`info` 会把日志刷满。
    // 排查性能时按 `listWorks` 过滤即可。
    diag.debug(
      '媒体库',
      'listWorks：${out.length} 部，${sw.elapsedMilliseconds}ms'
      '（主查询 $selectMs ms，limit=$limit offset=$offset）',
    );
    return out;
  }

  /// 把「已被折叠进来的源作品」的文件数 / 体积 / 季数并进返回值。
  ///
  /// 只改**返回值**，不写回库里 —— 理由见接口文档（写回会被重扫冲掉）。
  ///
  /// 只处理**确实有源折进来**的那些行：没有折叠过的行原样返回。这一点不是
  /// 优化而是**正确性**要求 —— 老库里 `item_count` 与 `media_items` 的真实
  /// 行数本来就可能不一致（`deleteItemsNotIn` 只删项、不减这一列），
  /// 顺手重算会把一批与归一无关的作品的显示数字改掉。
  Future<List<MediaWork>> _withUnionStats(List<MediaWork> works) async {
    if (works.isEmpty) return works;
    final sw = Stopwatch()..start();
    final stats = await _unionStats(works.map((w) => w.key).toList());
    final ms = sw.elapsedMilliseconds;
    if (stats.isEmpty) {
      // 这条 SQL 曾经是列表最贵的一步（336ms / 172 部），所以它的耗时
      // 单独记一条：只有它能回答「列表为什么慢」。
      diag.debug('媒体库', '并集统计：本页没有折进源的作品，${ms}ms');
      return works;
    }

    final out = <MediaWork>[];
    for (final w in works) {
      final s = stats[w.key];
      out.add(
        s == null
            ? w
            : w.copyWith(
                itemCount: s.items,
                totalBytes: s.bytes,
                seasonCount: s.seasons,
              ),
      );
    }
    diag.debug(
      '媒体库',
      '并集统计：${stats.length} 个目标 / 本页 ${works.length} 部，${ms}ms',
    );
    return out;
  }

  /// 有源折进来的那些作品，其**并集**的文件数 / 体积 / 季数。
  ///
  /// ## 为什么是裸 SQL
  ///
  /// `season_count` 要的是 `COUNT(DISTINCT season)` **且只数 > 0 的季**
  /// （`0` 表示「没标季」，见 `WorkSeed.seasonCount`）。三个计数里两个带条件，
  /// drift 的表达式 API 没有条件聚合，硬凑要拆成两三条查询 —— 一条 SQL 更直白。
  ///
  /// ## 两个必须写对的地方
  ///
  ///   - **「自己名下的文件」与「折叠进来的文件」都要数**：只数后一半会把
  ///     目标自己那一份丢掉，表现是「合并后集数反而变少了」。这里靠 `src`
  ///     那个 CTE 的两段 `UNION ALL` 保证（旧版是 JOIN 条件里的一个 `OR`）；
  ///   - **`season` 是绝对数、不是增量**：`COUNT(DISTINCT …)` 不能相加
  ///     （目标有 S1、源也有 S1 时相加得 2，而并集只有 1 季），所以这里
  ///     直接算出并集的季数交给调用方**覆盖**。
  ///
  /// ## ⚠️ 别把两段 `UNION ALL` 合回 JOIN 条件里的一个 `OR`
  ///
  /// 旧版写的是 `JOIN media_items i ON i.group_key = t.key
  /// OR i.group_key IN (SELECT …)`。那个 `OR` 让连接条件**用不上任何索引**，
  /// SQLite 只能对每个目标键把 `media_items` 整表扫一遍 —— 实测（172 部作品 /
  /// 2886 个文件）这条查询要 **336ms**，而 `listWorks` 的其余部分合计不到
  /// 10ms。也就是说媒体库列表**每次**刷新（切分类、切排序、播完一集回来）
  /// 都要白等 300ms+，用户的感觉就是「列表显示特别慢」。
  ///
  /// 拆成两段**等值**连接后，同一份数据只要 **3ms**，且逐键比对结果完全一致。
  ///
  /// 第一段里那个 `EXISTS` **不能删**：它保证「没有源折进来的目标一行都不
  /// 出」。少了它，调用方会拿「按 `media_items` 重算的数字」去覆盖一批与归一
  /// 无关的作品 —— 而老库里 `item_count` 与真实行数本来就可能不一致
  /// （`deleteItemsNotIn` 只删项、不减这一列）。顺带一提，删掉 `EXISTS` 之后
  /// 那条 `OR` 查询实测要 **6.4 秒**（参与 OR 的目标从 9 个涨到 172 个）。
  ///
  /// 第二段刻意**不加**「目标在本页」的过滤：源行只有个位数（当前库里 11 条），
  /// 多算出来的目标调用方按 key 查表时自然被忽略，而少一个 `IN` 就少一份
  /// 绑定参数。
  Future<Map<String, ({int items, int bytes, int seasons})>> _unionStats(
    List<String> targetKeys,
  ) async {
    if (targetKeys.isEmpty) return const {};
    final marks = List.filled(targetKeys.length, '?').join(', ');
    final rows = await _db.customSelect(
      'WITH src AS ('
      '  SELECT t.key AS tgt, t.key AS src FROM media_works t '
      '   WHERE t.key IN ($marks) '
      '     AND EXISTS (SELECT 1 FROM media_works s WHERE s.merged_into = t.key) '
      '  UNION ALL '
      '  SELECT s.merged_into AS tgt, s.key AS src FROM media_works s '
      '   WHERE s.merged_into IS NOT NULL) '
      'SELECT s.tgt AS tgt, '
      '       COUNT(i.id) AS items, '
      '       COALESCE(SUM(i.size_bytes), 0) AS bytes, '
      '       COUNT(DISTINCT CASE WHEN i.season > 0 THEN i.season END) AS seasons '
      'FROM src s JOIN media_items i ON i.group_key = s.src '
      'GROUP BY s.tgt',
      variables: [for (final k in targetKeys) Variable<String>(k)],
      readsFrom: {_db.mediaWorks, _db.mediaItems},
    ).get();

    return {
      for (final r in rows)
        r.read<String>('tgt'): (
          items: r.read<int>('items'),
          bytes: r.read<int>('bytes'),
          seasons: r.read<int>('seasons'),
        ),
    };
  }

  /// 作品列表的**基础筛选条件**（分类 / 搜索 / 「播过没有」/ 「刮过没有」/ 结构）。
  ///
  /// 返回 `null` 表示「一条都不限」—— 调用方可以据此完全跳过 `WHERE`，
  /// 而不是塞一个恒真表达式进去。
  ///
  /// ## 为什么要抽出来
  ///
  /// [listWorks]、[countWorksByYear]、[countWorksByGenre] 三处都要这一份
  /// 条件，而其中两条判据都很微妙：
  ///
  ///   - **分类**要处理「空串 = 还没判定过」的历史行（见 [_categoryCondition]）；
  ///   - **搜索**要同时命中标题与**文件名**（EXISTS 子查询）；
  ///   - **来源**要问「名下有该网盘的文件」（EXISTS 子查询，且穿透折叠）。
  ///
  /// 三处各写一遍迟早会漂移，而漂移的表现是「列表和面板角标对不上」——
  /// 用户看得见，却完全猜不出是哪一处的问题。
  Expression<bool>? _workConditions({
    MediaKind? kind,
    MediaCategory? category,
    bool playedOnly = false,
    bool scrapedOnly = false,
    bool followedOnly = false,
    String? query,
    Set<DriveProvider>? providers,
  }) {
    final t = _db.mediaWorks;
    Expression<bool>? cond;

    void add(Expression<bool> c) => cond = cond == null ? c : (cond! & c);

    // 已被折叠走的别名行一律不算「作品」—— 这是归一在用户眼里的全部表现。
    //
    // 放在这里而不是各查询里，是因为 [listWorks]、[countWorksByYear]、
    // [countWorksByGenre] 三处共用本方法；漏掉任何一处就会立刻出现
    // 「列表 11 部、角标写 12」这种用户一眼看得见却查不出来的不一致。
    add(t.mergedInto.isNull());

    if (kind != null) add(t.kind.equals(kind.name));

    // 「最近播放」栏。判据是 `last_played_at IS NOT NULL` ——
    // **不是**「比某个时间新」：后者会把「上个月看过」也算成没看过，
    // 而这一栏的意思是「我看过的」，不是「我最近看的」（排序负责「最近」）。
    if (playedOnly) add(t.lastPlayedAt.isNotNull());

    // 「已刮削」。判据是 `source = 'online'`，**不是** `MediaWork.isScraped`
    // （那一位还含 `manual`，而「自定义」恰恰会清掉在线信息）。
    //
    // 与内存实现的 `w.source == ScrapeSource.online` 必须同口径：两边不一致
    // 会让「用替身跑过的用例在真库上失败」变成一个谜。
    if (scrapedOnly) add(t.source.equals(ScrapeSource.online.name));

    // 「追剧」栏。判据是**用户开关** `followed`，不是「有更新」——
    // 有更新的那几部只是排在前面（见 [listWorks] 里的排序），
    // 仍然全都在这一栏里。写成 `new_item_count > 0` 的话，用户点进
    // 「追剧」会看到「只有两部」，而他一共追了十部。
    if (followedOnly) add(t.followed.equals(true));

    if (category != null) add(_categoryCondition(category));

    // 「来源」：判据是「名下有来自这些网盘的文件」。
    //
    // ⛔ **不是**作品行的 `provider` 列。那一列记的是「最后扫描到它的
    // 是哪家」，而作品的 key 是 `groupKey`（由片名算出，不带网盘前缀）——
    // 同一部剧同时存在于两家时只有一行作品，那一列的值取决于谁的扫描
    // 后跑完。拿它筛会得到「同一部剧有时在夸克栏、有时在百度栏」，
    // 而且每次重扫都可能变。
    //
    // ⚠️ 必须**穿透折叠**：归一不搬 `media_items.group_key`，被折走那部的
    // 文件仍挂在它自己的键下。只查目标键的话，「一部在夸克、一部在百度、
    // 被合成一行」的剧两边都筛不出来 —— 而它恰恰是跨来源最典型的形状。
    //
    // 内层别名与下面搜索那段同一个理由：不起别名时内层会把自己那一行
    // 解析成外层，生成 `merged_into = key` 这种恒假条件，**且不报错**。
    if (providers != null && providers.isNotEmpty) {
      final providerIds =
          providers.map((p) => p.id).toList(growable: false);

      // ⛔ 必须**穿透折叠**（理由见下方注释，与搜索分支同一条）。
      //
      // 但这里**不是**「相关子查询 + OR」的旧写法 —— 那正是来源筛选卡到
      // 几十秒的根因：旧写法对每条作品行都跑一条 `group_key = t.key OR
      // group_key IN (owners)` 的 EXISTS，SQLite 对相关子查询里的 OR **不**走
      // 索引，于是每条作品行都把 `media_items` 整表扫一遍（O(作品数 × 文件数)）。
      //
      // 改成**非相关**的一次性计算：先把「名下有这些来源文件的 group_key」
      // 用一条查询算出来（media_items 全程只扫 / 查一遍），作品行再去命中。
      // 这样耗时与作品数无关，只跟文件总数成一次扫描 —— 加不加索引都稳。
      final matchingKeys = _db.selectOnly(_db.mediaItems)
        ..addColumns([_db.mediaItems.groupKey])
        ..where(_db.mediaItems.provider.isIn(providerIds));

      // 这些 group_key 对应的「目标作品」：某别名（key ∈ matchingKeys）被折进了谁。
      final foldedTargets = _db.selectOnly(_db.mediaWorks)
        ..addColumns([_db.mediaWorks.mergedInto])
        ..where(_db.mediaWorks.mergedInto.isNotNull() &
            _db.mediaWorks.key.isInQuery(matchingKeys));

      add(t.key.isInQuery(matchingKeys) | t.key.isInQuery(foldedTargets));
    }

    final trimmed = query?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      final like = '%$trimmed%';
      // 搜索必须**穿透折叠**：文件名命中「这部作品自己名下的」或
      // 「已被折叠进来的那几部名下的」都算。少这一层就会出现
      // 「搜 S02E05 搜不到」，而那一集明明就列在这部剧的详情页里。
      //
      // 同样用**非相关**的一次性计算（见来源分支的注释）：先把「文件名命中
      // 搜索词的所有 group_key」算出来，作品行再去命中。这样不会回到「逐作品
      // 扫 media_items 几十秒」的老路，且与来源筛选共用同一套口径。
      final matchingKeys = _db.selectOnly(_db.mediaItems)
        ..addColumns([_db.mediaItems.groupKey])
        ..where(_db.mediaItems.name.like(like));

      // 这些 group_key 对应的「目标作品」：某别名（key ∈ matchingKeys）被折进了谁。
      final foldedTargets = _db.selectOnly(_db.mediaWorks)
        ..addColumns([_db.mediaWorks.mergedInto])
        ..where(_db.mediaWorks.mergedInto.isNotNull() &
            _db.mediaWorks.key.isInQuery(matchingKeys));

      add(t.title.like(like) |
          t.key.isInQuery(matchingKeys) |
          t.key.isInQuery(foldedTargets));
    }

    return cond;
  }

  /// 单个分类的 SQL 条件。
  ///
  /// 空串是「还没判定过」（v3 之前的行）。这里用与 `_categoryOf` 同一套口径
  /// 现算，等价于「空串时按 kind 猜」。写进 SQL 而不是拉回来在 Dart 里过滤，
  /// 是为了让分类筛选仍然是索引上的一次范围扫描 —— 几千部作品在 Dart 侧
  /// 过滤会让「点一下分类栏」卡住半秒。
  ///
  /// 判据与 `_categoryOf` 保持一致：**先看结构（kind），再看关键词**。
  /// 这里只能表达结构那一半（SQL 里做不了关键词匹配），所以命中的是
  /// 「电影 / 剧集 / 其他」这三档；关键词档（动漫 / 综艺 / 纪录片）只认
  /// 已经落库的值 —— 而落库由回填与扫描保证。
  Expression<bool> _categoryCondition(MediaCategory category) {
    final t = _db.mediaWorks;
    return switch (category) {
      MediaCategory.movie => t.category.equals(category.name) |
          (t.category.equals('') & t.kind.equals(MediaKind.movie.name)),
      MediaCategory.series => t.category.equals(category.name) |
          (t.category.equals('') & t.kind.equals(MediaKind.episode.name)),
      MediaCategory.other => t.category.equals(category.name) |
          (t.category.equals('') & t.kind.equals(MediaKind.unknown.name)),
      MediaCategory.anime ||
      MediaCategory.variety ||
      MediaCategory.documentary =>
        t.category.equals(category.name),
    };
  }

  /// 排序规则。
  ///
  /// 每一档都用「年份倒序 → 标题升序」收尾，保证**同一档内顺序稳定** ——
  /// 否则评分相同的一批作品每次刷新都会换位置，看起来像列表在乱跳。
  ///
  /// `lastPlayedAt` 的 NULL 用 `OrderingTerm.desc` 时在 SQLite 里排最后
  /// （NULL 被视为最小值），这正是「没播过的垫底」想要的效果，
  /// 所以不需要额外的 `NULLS LAST`（SQLite 也不支持那个语法）。
  List<OrderingTerm Function($MediaWorksTable)> _orderingFor(WorkSort sort) {
    final tie = <OrderingTerm Function($MediaWorksTable)>[
      (t) => OrderingTerm.desc(t.year),
      (t) => OrderingTerm.asc(t.title),
    ];
    return switch (sort) {
      WorkSort.recentModified => [
          // `lastModifiedAt` 为 NULL 时（没拿到网盘修改时间），
          // `OrderingTerm.desc` 会把它排最后 —— 正好是我们想要的效果。
          (t) => OrderingTerm.desc(t.lastModifiedAt),
          ...tie,
        ],
      WorkSort.recentAdded => [
          // `firstSeenAt` 为 NULL 时（老库 v6 之前没有这列），
          // `OrderingTerm.desc` 会把它排最后。
          (t) => OrderingTerm.desc(t.firstSeenAt),
          ...tie,
        ],
      WorkSort.recentPlayed => [
          (t) => OrderingTerm.desc(t.lastPlayedAt),
          ...tie,
        ],
      WorkSort.rating => [
          (t) => OrderingTerm.desc(t.rating),
          ...tie,
        ],
      WorkSort.year => [
          (t) => OrderingTerm.desc(t.year),
          (t) => OrderingTerm.asc(t.title),
        ],
      WorkSort.title => [(t) => OrderingTerm.asc(t.title)],
    };
  }

  /// 把 `category` 列修正到当前规则下的正确值。
  ///
  /// ## 它现在管两件事（以前只管一件）
  ///
  ///   1. **老库回填**：v3 之前入库的行 `category` 是空串（那时还没有这一列），
  ///      现算一次补上；
  ///   2. **让刮削结果对老数据也生效**：`WorkScraper` 会把 TMDB 的类型
  ///      （`genres`）折算成栏目，但那只对**这次之后**的刮削有效。用户已经
  ///      刮过的那批作品里 `genres` 早就在库、`category` 却还是扫描期判的
  ///      旧值 —— 这一遍负责对齐，否则用户得逐部重刮才看得到分类变对。
  ///
  /// ## 两件事的判据不同，别合并
  ///
  ///   - 空串 → 走完整的 [MediaCategoryGuesser.guessFromWork]（没有任何既往
  ///     判定可保留，只能从头猜）；
  ///   - 非空串 → **只看 `genres`**。绝不能走完整 `guess`：它的最后一步是
  ///     「按 kind 落电影/剧集」，会把扫描期靠目录名判出来的「综艺」冲成
  ///     「剧集」（理由见 `WorkScraper._categoryFor` 的长注释）。
  ///
  /// ## 为什么不再用 `where(category = '')` 缩小范围
  ///
  /// 加上第 2 件事之后，「哪些行需要修」取决于 `genres` 的内容，光看
  /// `category` 已经判断不出来了。多读几列的开销可以忽略（几千行 × 5 个短
  /// 文本列），而**只在真的要变时才写** —— 修好之后每次启动都是
  /// 「读一遍、零写入」，会自然收敛。
  @override
  Future<int> backfillWorkCategories() async {
    // ⚠️ 这是首屏的**第一条**查询，而 drift 是懒打开的 —— 所以
    // 「开库 + 迁移 + `beforeOpen`」的耗时也计在这一段里。别把它当成回填
    // 本身的成本：`beforeOpen` 那条日志会单独交代开库那一段。
    final sw = Stopwatch()..start();
    // 只取需要的列：几千行作品表上做一次全列物化是浪费。
    final rows = await (_db.selectOnly(_db.mediaWorks)
          ..addColumns([
            _db.mediaWorks.key,
            _db.mediaWorks.kind,
            _db.mediaWorks.title,
            _db.mediaWorks.genres,
            _db.mediaWorks.category,
            _db.mediaWorks.categoryManual,
          ]))
        .get();
    final readMs = sw.elapsedMilliseconds;

    if (rows.isEmpty) {
      diag.info(
        '数据库',
        '分类回填：库里还没有作品，${sw.elapsedMilliseconds}ms'
        '（读表 $readMs ms，含首次开库/迁移）',
      );
      return 0;
    }

    var fixed = 0;
    await _db.batch((batch) {
      for (final row in rows) {
        final key = row.read(_db.mediaWorks.key);
        if (key == null) continue;

        // 用户手动指定的分类不参与回填 —— 那是用户改过的，不归自动逻辑管。
        if (row.read(_db.mediaWorks.categoryManual) == true) continue;

        final stored = row.read(_db.mediaWorks.category) ?? '';
        final genres = _stringList(row.read(_db.mediaWorks.genres) ?? '[]');

        final MediaCategory? target;
        if (stored.isEmpty) {
          target = MediaCategoryGuesser.guessFromWork(
            kind: MediaKind.values.firstWhere(
              (k) => k.name == row.read(_db.mediaWorks.kind),
              orElse: () => MediaKind.unknown,
            ),
            title: row.read(_db.mediaWorks.title) ?? '',
            genres: genres,
          );
        } else {
          // 非空：只看 genres 能不能给出结论；给不出就**保留原值**
          // （null 表示「这条证据没意见」，不是「归到其他」）。
          target = MediaCategoryGuesser.fromGenres(genres);
        }

        if (target == null || target.name == stored) continue;

        batch.update(
          _db.mediaWorks,
          MediaWorksCompanion(category: Value(target.name)),
          where: (t) => t.key.equals(key),
        );
        fixed++;
      }
    });

    diag.info(
      '数据库',
      '分类回填：扫 ${rows.length} 行、修正 $fixed 行，'
      '${sw.elapsedMilliseconds}ms（读表 $readMs ms，含首次开库/迁移）',
    );
    return fixed;
  }

  @override
  Future<Map<MediaCategory, int>> countWorksByCategory() async {
    final count = _db.mediaWorks.key.count();
    final query = _db.selectOnly(_db.mediaWorks)
      ..addColumns([_db.mediaWorks.category, count])
      // 折叠走的别名行不进角标：角标必须严格等于「点进去能看到的条数」。
      ..where(_db.mediaWorks.mergedInto.isNull())
      ..groupBy([_db.mediaWorks.category]);

    final out = <MediaCategory, int>{};
    for (final row in await query.get()) {
      final raw = row.read(_db.mediaWorks.category) ?? '';
      final n = row.read(count) ?? 0;
      // 空串（还没回填）不单独成栏 —— 归到「其他」，与 `_categoryOf` 的
      // 兜底口径一致：界面上的角标之和应当等于作品总数，
      // 多出一个「未分类」的隐藏桶只会让数字对不上。
      final category =
          raw.isEmpty ? MediaCategory.other : MediaCategory.fromName(raw);
      out[category] = (out[category] ?? 0) + n;
    }
    return out;
  }

  @override
  Future<int> countPlayedWorks() async {
    final expr = _db.mediaWorks.key.count();
    final row = await (_db.selectOnly(_db.mediaWorks)
          ..addColumns([expr])
          ..where(_db.mediaWorks.lastPlayedAt.isNotNull() &
              _db.mediaWorks.mergedInto.isNull()))
        .getSingle();
    return row.read(expr) ?? 0;
  }

  @override
  Future<Map<int, int>> countWorksByYear({
    MediaCategory? category,
    bool playedOnly = false,
    bool scrapedOnly = false,
    bool followedOnly = false,
    String? query,
    Set<DriveProvider>? providers,
  }) async {
    // 只读 `year` 一列：作品表有十几列，为了一组数字把整行物化是浪费。
    //
    // 不在 SQL 里 `GROUP BY year`：`year` 可能为 NULL，而 SQL 的 `GROUP BY`
    // 会把所有 NULL 归成一个桶（一个「未知年份」的选项）—— 那正是我们要
    // 排除的（没有年份的作品归不进任何年份）。在 Dart 里跳过 NULL 更直白，
    // 且与内存实现逐字一致。
    final q = _db.selectOnly(_db.mediaWorks)
      ..addColumns([_db.mediaWorks.year]);
    // 与 `listWorks` 共用条件：角标必须严格等于「清空年份/类型后列表里的
    // 条数」，否则用户会点到一个空列表（理由见接口文档）。
    final cond = _workConditions(
      category: category,
      playedOnly: playedOnly,
      scrapedOnly: scrapedOnly,
      followedOnly: followedOnly,
      query: query,
      providers: providers,
    );
    if (cond != null) q.where(cond);

    final out = <int, int>{};
    for (final row in await q.get()) {
      final y = row.read(_db.mediaWorks.year);
      // 没有年份的作品不进表 —— 与 `listWorks` 的年份过滤口径一致。
      if (y == null) continue;
      out[y] = (out[y] ?? 0) + 1;
    }
    return out;
  }

  @override
  Future<Map<String, int>> countWorksByGenre({
    MediaCategory? category,
    bool playedOnly = false,
    bool scrapedOnly = false,
    bool followedOnly = false,
    String? query,
    Set<DriveProvider>? providers,
  }) async {
    // 类型存在 `genres` 列（JSON 数组文本）里，SQL 数不出来 ——
    // 只能读出这一列在 Dart 里拆。好在仍然只读一列、不碰整行。
    final q = _db.selectOnly(_db.mediaWorks)
      ..addColumns([_db.mediaWorks.genres]);
    final cond = _workConditions(
      category: category,
      playedOnly: playedOnly,
      scrapedOnly: scrapedOnly,
      followedOnly: followedOnly,
      query: query,
      providers: providers,
    );
    if (cond != null) q.where(cond);

    final out = <String, int>{};
    for (final row in await q.get()) {
      // 去重：`genres` 理论上不重复，但数据脏了时角标也不该大于作品数。
      for (final g in _stringList(row.read(_db.mediaWorks.genres)).toSet()) {
        out[g] = (out[g] ?? 0) + 1;
      }
    }
    return out;
  }

  @override
  Future<Map<DriveProvider, int>> countWorksByProvider({
    MediaCategory? category,
    bool playedOnly = false,
    bool scrapedOnly = false,
    bool followedOnly = false,
    String? query,
  }) async {
    // 逐个来源各数一次，条件用的是 `_workConditions` 里**同一个**
    // `providers` 分支 —— 所以角标天然等于「只勾这一个来源时列表里有几部」。
    //
    // ## 为什么不做成一条 `GROUP BY i.provider`
    //
    // 那条 SQL 要自己把「哪些文件算这部作品的」再表达一遍（穿透折叠），
    // 于是「什么算属于某来源」就有了**第二份**判据。两份判据一旦分家，
    // 症状是「角标写 5、点下去 3 条」—— 用户看得见，却完全猜不出哪一处
    // 错了。多跑两三条 COUNT 换一份单一判据，这笔账划算：它只在**打开
    // 筛选面板**时跑，且 Riverpod 会缓存结果。
    final out = <DriveProvider, int>{};
    for (final p in DriveProvider.values) {
      final q = _db.selectOnly(_db.mediaWorks)
        ..addColumns([_db.mediaWorks.key.count()]);
      final cond = _workConditions(
        category: category,
        playedOnly: playedOnly,
        scrapedOnly: scrapedOnly,
        followedOnly: followedOnly,
        query: query,
        providers: {p},
      );
      if (cond != null) q.where(cond);
      final n = await q
          .map((row) => row.read(_db.mediaWorks.key.count()) ?? 0)
          .getSingle();
      // 0 条的来源不进表：面板据此不画那颗 chip（见接口文档）。
      if (n > 0) out[p] = n;
    }
    return out;
  }

  @override
  Future<List<MediaItem>> itemsForWork(String groupKey) async {
    final sw = Stopwatch()..start();
    // **并集**：自己名下的 + 所有已折叠进来的源作品名下的。
    //
    // 归一之后目标作品必须真的「包含」另一部的内容，否则用户看到的是
    // 「两个格子变成一个，但集数少了一半」。口径与内存实现一致。
    //
    // 用 `IN (子查询)` 而不是「先查源 key 再拼字面量」：折叠的层数只有
    // 一层（不允许链），所以这个子查询永远只是一次索引查找。
    final owners = _db.selectOnly(_db.mediaWorks)
      ..addColumns([_db.mediaWorks.key])
      ..where(_db.mediaWorks.mergedInto.equals(groupKey));

    final rows = await (_db.select(_db.mediaItems)
          ..where((t) => t.groupKey.equals(groupKey) | t.groupKey.isInQuery(owners))
          // 排序在 Dart 侧做（见下），SQL 侧只保证稳定
          ..orderBy([(t) => OrderingTerm.asc(t.name)]))
        .get();
    final items = rows.map(_toItem).toList();
    // 「季 → 部 → 集 → 名称」。放在 Dart 里排是因为 SQL 的 NULL 排序行为
    // 在各驱动/版本上不一致（电影没有季集号），而这里必须稳定。
    //
    // ⚠️ 「季在外、部在内」这条口径**必须与详情页的层级选择器一致** ——
    // 两处排法不同就会出现「选择器高亮 Part.1、列表第一行却是 Part.2」。
    items.sort((a, b) {
      final s = (a.season ?? 0).compareTo(b.season ?? 0);
      if (s != 0) return s;
      final p = a.partOrder.compareTo(b.partOrder);
      if (p != 0) return p;
      final e = (a.episode ?? 0).compareTo(b.episode ?? 0);
      if (e != 0) return e;
      return a.name.compareTo(b.name);
    });
    // 详情页与「点这部作品播哪一条」都走这里。它带一个 `IN (子查询)`，
    // 慢起来的表现是「点开一部剧要等一下」—— 单独记一条便于区分是它慢
    // 还是海报加载慢。
    diag.debug('媒体库', 'itemsForWork($groupKey)：${items.length} 个文件，'
        '${sw.elapsedMilliseconds}ms');
    return items;
  }

  @override
  Future<List<MediaItem>> listItems({
    String? pathPrefix,
    String? query,
    int limit = 20000,
    int offset = 0,
  }) async {
    final sw = Stopwatch()..start();
    final q = _db.select(_db.mediaItems);

    final prefix = pathPrefix?.trim();
    if (prefix != null && prefix.isNotEmpty) {
      final normalized = normalizeDrivePath(prefix);
      // 根就是「全部」，不必加条件 —— 加了反而会因为 `dir_path LIKE '/%'`
      // 把根目录下的文件（`dir_path` 恰好是 `/`）漏掉。
      if (normalized != driveRootPath) {
        final withSlash = drivePathWithTrailingSlash(normalized);
        // `dir_path` 一律带结尾斜杠，所以「自己 + 自己的子孙」就是
        // 「等于前缀」或「以 前缀/ 开头」。用带斜杠的前缀做 LIKE 是关键：
        // 不带的话 `/电影2` 会被当成 `/电影` 的子目录。
        q.where(
          (t) => t.dirPath.equals(withSlash) | t.dirPath.like('$withSlash%'),
        );
      }
    }

    final trimmed = query?.trim();
    if (trimmed != null && trimmed.isNotEmpty) {
      final like = '%$trimmed%';
      // 文件名与**展示路径**都要匹配：用户经常记得「在 /电影/科幻/ 下面」
      // 却记不住片名。LIKE 对 ASCII 大小写不敏感，中文按字节比 —— 够用。
      q.where((t) => t.name.like(like) | t.dirPath.like(like));
    }

    q
      ..orderBy([(t) => OrderingTerm.asc(t.dirPath)])
      ..limit(limit, offset: offset);

    final rows = await q.get();
    final items = rows.map(_toItem).toList();
    // 文件名在 SQL 里只能按字节序排（`第10期` 会跑到 `第2期` 前面），
    // 所以目录内再按自然序排一遍。行数受 [limit] 约束，这一遍很便宜。
    items.sort((a, b) {
      final byDir = a.dirPath.compareTo(b.dirPath);
      return byDir != 0 ? byDir : naturalCompare(a.name, b.name);
    });
    // 目录视图的「已入库」叠加层与文件夹浏览都读这张表（默认 limit 20000，
    // 等于全表物化）—— 全库文件数上万时它就是首屏最重的一条查询。
    diag.debug(
      '媒体库',
      'listItems：${items.length} 行，${sw.elapsedMilliseconds}ms'
      '（pathPrefix=${pathPrefix ?? "全部"}，limit=$limit offset=$offset）',
    );
    return items;
  }

  @override
  Future<MediaItem?> itemById(String id) async {
    final row = await (_db.select(_db.mediaItems)
          ..where((t) => t.id.equals(id))
          ..limit(1))
        .getSingleOrNull();
    return row == null ? null : _toItem(row);
  }

  @override
  Future<Map<String, Duration>> resumePositions(List<String> itemIds) async {
    if (itemIds.isEmpty) return const <String, Duration>{};

    // 用 `selectOnly` 只取两列：剧集列表可能一次问几十个 id，而
    // `select(mediaItems)` 会把每一行（含 flags、路径等）全部物化一遍 ——
    // 这一列在面板上只用来画一根细进度条。
    final query = _db.selectOnly(_db.mediaItems)
      ..addColumns([_db.mediaItems.id, _db.mediaItems.resumePositionMs])
      ..where(_db.mediaItems.id.isIn(itemIds));

    final out = <String, Duration>{};
    for (final row in await query.get()) {
      final ms = row.read(_db.mediaItems.resumePositionMs);
      final id = row.read(_db.mediaItems.id);
      if (id == null || ms == null || ms <= 0) continue;
      out[id] = Duration(milliseconds: ms);
    }
    return out;
  }

  @override
  Future<Map<String, Duration>> maxPositions(List<String> itemIds) async {
    if (itemIds.isEmpty) return const <String, Duration>{};

    // 与 [resumePositions] 同形，只换一列：详情页文件列表要拿它画进度条，
    // 两者都是「一次问几十个 id」的量级，所以同样只取两列。
    final query = _db.selectOnly(_db.mediaItems)
      ..addColumns([_db.mediaItems.id, _db.mediaItems.maxPositionMs])
      ..where(_db.mediaItems.id.isIn(itemIds));

    final out = <String, Duration>{};
    for (final row in await query.get()) {
      final ms = row.read(_db.mediaItems.maxPositionMs);
      final id = row.read(_db.mediaItems.id);
      if (id == null || ms == null || ms <= 0) continue;
      out[id] = Duration(milliseconds: ms);
    }
    return out;
  }

  @override
  Future<List<SubtitleTrack>> subtitlesForItem(String itemId) async {
    final rows = await (_db.select(_db.subtitleRefs)
          ..where((t) => t.itemId.equals(itemId)))
        .get();
    return rows.map(_toSubtitle).toList();
  }

  @override
  Future<ScanCursor?> loadScanCursor(DriveProvider provider) async {
    final row = await (_db.select(_db.scanCursors)
          ..where((t) => t.provider.equals(provider.id))
          ..limit(1))
        .getSingleOrNull();
    if (row == null) return null;

    List<PendingDir> pending = const [];
    try {
      final raw = jsonDecode(row.pendingDirs);
      if (raw is List) {
        pending = raw
            .whereType<Map>()
            .map((m) => PendingDir.fromJson(m.cast<String, Object?>()))
            .toList();
      }
    } catch (_) {
      pending = const [];
    }

    PendingDir? current;
    final cur = row.currentDir;
    if (cur != null && cur.isNotEmpty) {
      try {
        final raw = jsonDecode(cur);
        if (raw is Map) current = PendingDir.fromJson(raw.cast<String, Object?>());
      } catch (_) {
        current = null;
      }
    }

    return ScanCursor(
      provider: provider,
      rootId: row.rootId,
      rootPath: row.rootPath,
      pendingDirs: pending,
      currentDir: current,
      currentPageToken: row.currentPageToken,
      stage: ScanStage.values.firstWhere(
        (s) => s.name == row.stage,
        orElse: () => ScanStage.idle,
      ),
      scannedDirs: row.scannedDirs,
      scannedFiles: row.scannedFiles,
      foundTracks: row.foundTracks,
      totalBytes: row.totalBytes,
      failedDirs: row.failedDirs,
      lastError: row.lastError,
      updatedAt: row.updatedAt,
    );
  }

  @override
  Future<List<MediaItem>> recentlyPlayed({int limit = 20}) async {
    final rows = await (_db.select(_db.mediaItems)
          ..where((t) => t.lastPlayedAt.isNotNull())
          ..orderBy([(t) => OrderingTerm.desc(t.lastPlayedAt)])
          ..limit(limit))
        .get();
    return rows.map(_toItem).toList();
  }

  @override
  Future<List<MediaItem>> recentlyAdded({int limit = 20}) async {
    final rows = await (_db.select(_db.mediaItems)
          ..orderBy([(t) => OrderingTerm.desc(t.firstSeenAt)])
          ..limit(limit))
        .get();
    return rows.map(_toItem).toList();
  }

  @override
  Future<int> countItems() async {
    final expr = _db.mediaItems.id.count();
    final row = await (_db.selectOnly(_db.mediaItems)..addColumns([expr]))
        .getSingle();
    return row.read(expr) ?? 0;
  }

  @override
  Future<int> countWorks() async {
    final expr = _db.mediaWorks.key.count();
    final row = await (_db.selectOnly(_db.mediaWorks)
          ..addColumns([expr])
          ..where(_db.mediaWorks.mergedInto.isNull()))
        .getSingle();
    return row.read(expr) ?? 0;
  }

  @override
  Future<DateTime?> latestLibraryChangeAt() async {
    // 取「作品 updated_at」与「媒体项 first_seen_at」的最大值。
    //
    // ⛔ **不含 `media_items.last_played_at`**（2026-10-07 摘掉）。播放进度
    //    现在有独立通道（`playback_progress.json`），把它算进媒体库的同步
    //    判据会让「看一集」触发一次整份 `.ccbak` 的上传 / 覆盖 —— 见接口上
    //    `latestLibraryChangeAt` 的文档。Android 端必须同时改。
    final workExpr = _db.mediaWorks.updatedAt.max();
    final seenExpr = _db.mediaItems.firstSeenAt.max();

    final workRow = await (_db.selectOnly(_db.mediaWorks)..addColumns([workExpr]))
        .getSingle();
    final itemRow = await (_db.selectOnly(_db.mediaItems)..addColumns([seenExpr]))
        .getSingle();

    DateTime? latest = workRow.read(workExpr);
    final seen = itemRow.read(seenExpr);
    if (seen != null && (latest == null || seen.isAfter(latest))) latest = seen;
    return latest;
  }

  // -------------------------------------------------------------------
  // 映射
  // -------------------------------------------------------------------

  MediaItemsCompanion _toCompanion(
    MediaItem item, {
    required DateTime firstSeenAt,
    bool skipFirstSeen = false,
  }) =>
      MediaItemsCompanion(
        id: Value(item.id),
        provider: Value(item.provider.id),
        fileId: Value(item.fileId),
        name: Value(item.name),
        dirId: Value(item.dirId),
        dirPath: Value(item.dirPath),
        groupKey: Value(item.groupKey),
        kind: Value(item.kind.name),
        title: Value(item.title),
        year: Value(item.year),
        season: Value(item.season),
        episode: Value(item.episode),
        episodeEnd: Value(item.episodeEnd),
        part: Value(item.part),
        partLabel: Value(item.partLabel),
        container: Value(item.container.name),
        resolution: Value(item.resolution?.label),
        sizeBytes: Value(item.sizeBytes),
        modifiedAt: Value(item.modifiedAt),
        // 更新路径上**只在有新值时写**（与下面 `thumbUrl` 同一条理由）：
        // 时长会由播放器实测回填（`saveDurationIfMissing`），而**扫描拿不到
        // 时长时是 `null`**（百度默认不下发）。直接写 null 会把回填的值抹掉，
        // 现象是「重新扫描一次，进度条又全没了」—— 而扫描本身不报任何错。
        durationMs: skipFirstSeen && item.durationMs == null
            ? const Value.absent()
            : Value(item.durationMs),
        source: Value(item.source),
        videoCodec: Value(item.videoCodec),
        audioCodec: Value(item.audioCodec),
        flags: Value(jsonEncode(item.flags.toList())),
        releaseGroup: Value(item.releaseGroup),
        isSampleOrExtra: Value(item.isSampleOrExtra),
        // 更新路径上**只在有新值时写**：夸克对「还没生成预览图」的文件
        // 不下发 `thumbnail` 字段，直接写 null 会把上一次扫描拿到的地址
        // 抹掉（而那个地址是有效的，只是这次响应里没带）。
        // 插入路径不受影响 —— 那时本来就没有旧值可丢。
        thumbUrl: skipFirstSeen && item.thumbUrl == null
            ? const Value.absent()
            : Value(item.thumbUrl),
        // 锚点与地址**同进同退**：只有「地址也保留了旧值」时才保留旧锚点
        // （本次没图 + 没锚点 → 整对不动）。本次换了图却留着上一次的人脸
        // 位置，`PosterImage` 会拿甲图的锚点去裁乙图 —— 人物被切出画面，
        // 而没有任何报错。
        faceAnchorX: skipFirstSeen &&
                item.thumbUrl == null &&
                item.faceAnchorX == null
            ? const Value.absent()
            : Value(item.faceAnchorX),
        // 与 `thumbUrl` 同一条规则、同一个理由：夸克对「还没处理完」的文件
        // 不下发尺寸字段，直接写 null 会把上一次扫描拿到的实测值抹掉。
        videoWidth: skipFirstSeen && item.videoWidth == null
            ? const Value.absent()
            : Value(item.videoWidth),
        videoHeight: skipFirstSeen && item.videoHeight == null
            ? const Value.absent()
            : Value(item.videoHeight),
        firstSeenAt: skipFirstSeen ? const Value.absent() : Value(firstSeenAt),
        updatedAt: Value(item.updatedAt),
      );

  MediaWorksCompanion _workCompanion(MediaWork w) =>
      MediaWorksCompanion(
        key: Value(w.key),
        provider: Value(w.provider.id),
        kind: Value(w.kind.name),
        category: Value(w.category.name),
        categoryManual: Value(w.categoryManual),
        title: Value(w.title),
        originalTitle: Value(w.originalTitle),
        year: Value(w.year),
        overview: Value(w.overview),
        posterUrl: Value(w.posterUrl),
        posterFile: Value(w.posterFile),
        posterFaceX: Value(w.posterFaceX),
        backdropUrl: Value(w.backdropUrl),
        backdropFile: Value(w.backdropFile),
        rating: Value(w.rating),
        genres: Value(jsonEncode(w.genres)),
        genresManual: Value(w.genresManual),
        onlineId: Value(w.onlineId),
        source: Value(w.source.name),
        scrapedAt: Value(w.scrapedAt),
        itemCount: Value(w.itemCount),
        totalBytes: Value(w.totalBytes),
        seasonCount: Value(w.seasonCount),
        mergedInto: Value(w.mergedInto),
        introStartMs: Value(w.introStartMs),
        introEndMs: Value(w.introEndMs),
        followed: Value(w.followed),
        followStartedAt: Value(w.followStartedAt),
        followCheckedAt: Value(w.followCheckedAt),
        newItemCount: Value(w.newItemCount),
        lastModifiedAt: Value(w.lastModifiedAt),
        firstSeenAt: Value(w.firstSeenAt),
        lastPlayedAt: Value(w.lastPlayedAt),
        updatedAt: Value(w.updatedAt),
      );

  SubtitleRefsCompanion _toSubtitleCompanion(SubtitleRef ref) {
    final t = ref.track;
    return SubtitleRefsCompanion(
      id: Value(t.id),
      itemId: Value(ref.itemId),
      origin: Value(t.origin.name),
      label: Value(t.label),
      format: Value(t.format.name),
      languageCode: Value(t.language?.code),
      languageLabel: Value(t.language?.label),
      fileId: Value(t.fileId),
      fileName: Value(t.fileName),
      localPath: Value(t.localPath),
      embeddedTrackId: Value(t.embeddedTrackId),
      isForced: Value(t.isForced),
      isSdh: Value(t.isSdh),
      isDefault: Value(t.isDefault),
    );
  }

  MediaItem _toItem(MediaItemRow row) => MediaItem(
        provider: DriveProvider.fromId(row.provider) ?? DriveProvider.quark,
        fileId: row.fileId,
        name: row.name,
        dirId: row.dirId,
        dirPath: row.dirPath,
        groupKey: row.groupKey,
        kind: MediaKind.values.firstWhere(
          (k) => k.name == row.kind,
          orElse: () => MediaKind.unknown,
        ),
        title: row.title,
        year: row.year,
        season: row.season,
        episode: row.episode,
        episodeEnd: row.episodeEnd,
        part: row.part,
        partLabel: row.partLabel,
        container: VideoContainer.values.firstWhere(
          (c) => c.name == row.container,
          orElse: () => VideoContainer.other,
        ),
        // **实测优先**：库里存着原始像素时现算一遍，而不是直接信 `resolution`
        // 那一列。这样归挡规则改进后老数据不用重扫就能受益，也顺便让
        // 「列里存的是文件名猜的、像素却是实测的」这类历史行自动纠正过来。
        resolution: VideoFormats.resolutionFromDimensions(
              row.videoWidth,
              row.videoHeight,
            ) ??
            _resolutionFromLabel(row.resolution),
        videoWidth: row.videoWidth,
        videoHeight: row.videoHeight,
        sizeBytes: row.sizeBytes,
        modifiedAt: row.modifiedAt,
        durationMs: row.durationMs,
        source: row.source,
        videoCodec: row.videoCodec,
        audioCodec: row.audioCodec,
        flags: _stringSet(row.flags),
        releaseGroup: row.releaseGroup,
        isSampleOrExtra: row.isSampleOrExtra,
        thumbUrl: row.thumbUrl,
        faceAnchorX: row.faceAnchorX,
        lastPlayedAt: row.lastPlayedAt,
        firstSeenAt: row.firstSeenAt,
        updatedAt: row.updatedAt,
      );

  MediaWork _toWork(MediaWorkRow row) => MediaWork(
        key: row.key,
        provider: DriveProvider.fromId(row.provider) ?? DriveProvider.quark,
        kind: MediaKind.values.firstWhere(
          (k) => k.name == row.kind,
          orElse: () => MediaKind.unknown,
        ),
        category: _categoryOf(row),
        categoryManual: row.categoryManual,
        title: row.title,
        originalTitle: row.originalTitle,
        year: row.year,
        overview: row.overview,
        posterUrl: row.posterUrl,
        posterFile: row.posterFile,
        posterFaceX: row.posterFaceX,
        backdropUrl: row.backdropUrl,
        backdropFile: row.backdropFile,
        rating: row.rating,
        genres: _stringList(row.genres),
        genresManual: row.genresManual,
        onlineId: row.onlineId,
        source: ScrapeSource.values.firstWhere(
          (s) => s.name == row.source,
          orElse: () => ScrapeSource.local,
        ),
        scrapedAt: row.scrapedAt,
        itemCount: row.itemCount,
        totalBytes: row.totalBytes,
        seasonCount: row.seasonCount,
        mergedInto: row.mergedInto,
        introStartMs: row.introStartMs,
        introEndMs: row.introEndMs,
        outroOffsetMs: row.outroOffsetMs,
        learnedIntroStartMs: row.learnedIntroStartMs,
        learnedIntroEndMs: row.learnedIntroEndMs,
        learnedOutroOffsetMs: row.learnedOutroOffsetMs,
        learnedSamples: row.learnedSamples,
        learnedAt: row.learnedAt,
        followed: row.followed,
        followStartedAt: row.followStartedAt,
        followCheckedAt: row.followCheckedAt,
        newItemCount: row.newItemCount,
        lastModifiedAt: row.lastModifiedAt,
        firstSeenAt: row.firstSeenAt,
        lastPlayedAt: row.lastPlayedAt,
        updatedAt: row.updatedAt,
      );

  /// 读出一个作品的分类。
  ///
  /// 库里存的是**判定结果**，空串表示「还没判定过」（v3 之前入库的行）。
  /// 后者在这里现算一次，而不是等回填 —— 这样即使用户从没触发过回填，
  /// 海报墙上也不会出现一整栏「其他」。
  ///
  /// 现算结果**不写回**：读路径里写库会让「打开媒体库」变成一次批量写，
  /// 而回填有专门的入口（`backfillWorkCategories`），职责分明。
  MediaCategory _categoryOf(MediaWorkRow row) {
    if (row.category.isNotEmpty) return MediaCategory.fromName(row.category);
    return MediaCategoryGuesser.guessFromWork(
      kind: MediaKind.values.firstWhere(
        (k) => k.name == row.kind,
        orElse: () => MediaKind.unknown,
      ),
      title: row.title,
      genres: _stringList(row.genres),
    );
  }

  SubtitleTrack _toSubtitle(SubtitleRefRow row) => SubtitleTrack(        id: row.id,
        origin: SubtitleOrigin.values.firstWhere(
          (o) => o.name == row.origin,
          orElse: () => SubtitleOrigin.cloudFile,
        ),
        label: row.label,
        format: SubtitleFormat.values.firstWhere(
          (f) => f.name == row.format,
          orElse: () => SubtitleFormat.other,
        ),
        language: row.languageCode == null
            ? null
            : SubtitleLanguage(
                code: row.languageCode!,
                label: row.languageLabel ?? row.languageCode!,
              ),
        fileId: row.fileId,
        fileName: row.fileName,
        localPath: row.localPath,
        embeddedTrackId: row.embeddedTrackId,
        isForced: row.isForced,
        isSdh: row.isSdh,
        isDefault: row.isDefault,
        isExternal: row.origin != SubtitleOrigin.embedded.name,
      );

  /// 分辨率按 **label** 反查，见 `tables.dart` 里 `resolution` 列的注释。
  static VideoResolution? _resolutionFromLabel(String? label) {
    if (label == null || label.isEmpty) return null;
    for (final r in VideoResolution.values) {
      if (r.label == label) return r;
    }
    return null;
  }

  static Set<String> _stringSet(String? json) {
    final list = _stringList(json);
    return list.toSet();
  }

  static List<String> _stringList(String? json) {
    if (json == null || json.isEmpty) return const [];
    try {
      final raw = jsonDecode(json);
      if (raw is List) return raw.map((e) => '$e').toList();
    } catch (_) {
      // 脏数据不该让整行读不出来
    }
    return const [];
  }
}
