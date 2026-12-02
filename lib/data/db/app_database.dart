import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/diagnostics/diag_log.dart';
import 'tables.dart';

part 'app_database.g.dart';

/// 本地索引库。
///
/// 全部数据都在本机：媒体项、作品元数据、字幕引用、续扫游标、设置。
///
/// **网盘是数据源，不是存储**：库里存的是索引与本地状态，网盘上那份文件
/// 始终是权威。只有用户**显式**发起的三件事会改动网盘（备份上传 / 批量
/// 删除 / 移动），没有任何后台任务会去写它。
@DriftDatabase(
  tables: [
    MediaItems,
    MediaWorks,
    SubtitleRefs,
    ScanCursors,
    Settings,
    PlaybackPrefs,
    DownloadTasks,
    SkipSamples,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  /// 打开磁盘上的库文件。
  ///
  /// `createInBackground` 让建库/迁移跑在后台 isolate：媒体库首次扫描时
  /// 可能有几千次写入，放在主 isolate 会直接卡住 UI 线程。
  ///
  /// ⚠️ 顺手记下「申请打开」的时刻（见 [_openRequestedAt]）。**必须在这里
  /// 记**，不能只在 [openAppDatabase] 里记：恢复备份是绕过 [openAppDatabase]
  /// 直接 `AppDatabase.openFile(File(dbPath))` 的，只在那一个入口记的话，
  /// 恢复时的 `beforeOpen` 会拿**启动那一刻**的旧时间戳去算，日志里于是出现
  /// 「从申请打开起 19846ms」这种把启动后半小时都算进去的假数字
  /// （2026-10-07 恢复备份时真的打出来过）。
  AppDatabase.openFile(File file)
      : super(NativeDatabase.createInBackground(file)) {
    _openRequestedAt = DateTime.now();
  }

  /// 内存库（测试用）。
  AppDatabase.memory() : super(NativeDatabase.memory());

  /// 当前 schema 版本。
  ///
  /// v1：首个版本（媒体项 / 作品 / 字幕引用 / 续扫游标 / 设置）。
  /// v2：`media_items.resumePositionMs` —— 续播位置。
  /// v3：`media_items.thumbUrl`（网盘缩略图）+ `media_works.category`（分类）。
  /// v4：`media_items.videoWidth` / `videoHeight`（网盘给的**实测**像素尺寸）。
  /// v5：`media_works.posterFaceX`（封面裁切用的人物锚点）。
  /// v6：`media_works.lastModifiedAt`（作品下所有文件的网盘修改时间最大值，
  ///     「最近修改」排序用）。
  /// v7：`media_works.firstSeenAt`（作品首次入库时间，「最近添加」排序用）。
  ///     之前这列隐式地由 `updatedAt` 兼任，但重扫时会刷新，导致「最近添加」
  ///     变成「最近被扫到」。
  /// v8：`media_works.categoryManual` / `genresManual` —— 用户手动指定
  ///     分类 / 类型标签的标记位。置位后重扫与重刮削都不再覆盖对应的列。
  /// v9：`media_items.part` / `partLabel` —— 「部」（`第X部` / `Part.N` /
  ///     `特别篇`）。与「季」构成两级细分，详情页据此画层级选择器。
  /// v10：`media_works.seasonCount` —— 作品下已标季号的季数，列表页卡片
  ///     显示「N 季」用（冗余列，避免每个作品一次 COUNT DISTINCT 子查询）。
  /// v11：`media_works.mergedInto` —— 跨目录归一的「已折叠进」标记。
  ///     非空的行在列表 / 角标里**不出现**，但行本身与它的文件原样保留，
  ///     所以撤销只是把这一列改回 `NULL`。
  /// v12：`media_works.introStartMs` / `introEndMs` —— 用户手标的「片头」
  ///     区间（毫秒，作品级）。文件自带章节（MKV 的 `Opening`）优先，
  ///     这一对是**兜底**：网盘上的剧集大多没有章节。
  /// v13：`media_items.faceAnchorX` —— **文件级**的封面人物锚点，与
  ///     `thumbUrl` 同源成对。作品级那份（`posterFaceX`）在刮到在线海报
  ///     时会被清掉，所以「清掉刮削 → 封面回落到网盘缩略图」那一刻，
  ///     锚点只能从文件行找回。
  /// v14：新增 `playback_prefs` 表 —— **逐文件**的播放偏好（画质 / 音轨 /
  ///     字幕 / 字幕开关 / 音效）。与前面几版加列不同，这一次是**新表**：
  ///     旧库升级后表是空的（语义正好是「这些文件都还没记过偏好」），
  ///     表现与升级前完全一致（全部走全局默认），所以不需要回填。
  /// v15：`media_items.maxPositionMs` —— **历史最大播放位置**（只增不减），
  ///     详情页「文件」列表靠它画每条的进度条。不能用 `resumePositionMs`
  ///     画：那一列看完会被清成 `NULL`，进度条会归零。
  ///     这一版**要回填**：续播点是历史最大位置的一个**下界**（看到过 12 分钟
  ///     就说明至少到过 12 分钟），不回填的话升级后所有老条目都显示「没看过」。
  /// v16：新增 `download_tasks` 表 —— 下载记录（排队 / 下载中 / 已暂停 /
  ///     已完成 / 失败 + 已下字节）。与 v14 的 `playback_prefs` 同一种改动：
  ///     **新表**，旧库升级后是空的，语义正好是「还没有任何下载任务」，
  ///     不需要回填。
  /// v17：`media_works` 加 4 列 —— 追剧 / 更新提醒（`followed` /
  ///     `followStartedAt` / `followCheckedAt` / `newItemCount`）。
  ///     与 v11 / v12 同一种改动：**不需要回填**，因为 4 列的默认值
  ///     （`false` / `NULL` / `NULL` / `0`）恰好表达「这部作品没在追剧」，
  ///     升级后的行为与升级前完全一致（只是多了一次「没在追」的判定）。
  ///
  ///     ⛔ 这一版是**跨端契约**：Android 端 `LibrarySchema.VERSION` 必须同时
  ///        改成 17，两边列名 / 类型 / 默认值逐字一致。只改一端的话，
  ///        另一端 `restore` 之后 `user_version` 对不上，会直接
  ///        `no such column: followed` —— 而且**没有任何迁移来兜底**。
  /// v18：新增 `skip_samples` 表 + `media_works` 加 6 列 ——
  ///     「跳过片头 / 片尾」的自动学习。
  ///
  ///     * 新表 `skip_samples`：**原始落点样本**（每次播放都可能写一行），
  ///       与 v14 / v16 同一种改动 —— 旧库升级后是空的，语义正好是
  ///       「还没有任何样本」，不需要回填；
  ///     * 6 列 `learned_intro_start_ms` / `learned_intro_end_ms` /
  ///       `learned_outro_start_ms` / `learned_outro_end_ms` /
  ///       `learned_samples` / `learned_at`：**聚合后的结论**。
  ///       全 nullable（`learned_samples` 默认 0），默认值语义正好是
  ///       「这部作品还没学过」⇒ 播放器回落到「章节 > 手标」的旧行为，
  ///       与升级前完全一致，**不需要回填**，也**没法**回填
  ///       （学习结果是用户看片行为攒出来的，旧库里根本没有）。
  ///
  ///     ⛔ 同样**必须两端同时改成 18**。这一版新增的是一张**表**，
  ///        不是几列 —— 只改一端的话，另一端会少一整张表，
  ///        而 `SkipSamples` 的写入会直接抛 `no such table: skip_samples`。
  /// 当前 schema 版本号（**静态常量**，供领域层引用）。
  ///
  /// ⛔ 必须是 `static const`：领域层 `LibraryBackupService` 要把它写进备份
  ///    清单，而它拿不到 `AppDatabase` 实例。写不了常量就只能自己填一个字面量，
  ///    而那个字面量会漂移 —— 曾经 `LibraryBackupService.schemaVersion`
  ///    默认成 `6`，于是**所有备份清单里写的版本号都是 6**，
  ///    `importBackup` 的「备份来自更高版本」校验（`> schemaVersion`）
  ///    永远为假、形同虚设（2026-10-07 排查恢复报错时发现）。
  static const int currentSchemaVersion = 19;

  @override
  int get schemaVersion => currentSchemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
          diag.info('数据库', '索引库已创建（schema v$schemaVersion）');
        },
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            // 加列时旧行的值是 NULL，而这一列的 NULL 语义正好是
            // 「没有可续的点」—— 所以**不需要回填**，也不需要默认值。
            await m.addColumn(mediaItems, mediaItems.resumePositionMs);
            diag.info('数据库', '索引库已升级到 v2（新增续播位置）');
          }
          if (from < 3) {
            // `thumbUrl` 的 NULL 语义是「这个文件没有预览图」，不需要回填；
            // 旧库会在下次扫描时自然补上。
            await m.addColumn(mediaItems, mediaItems.thumbUrl);
            // `category` 有 `DEFAULT ''`，SQLite 的 `ADD COLUMN` 会把旧行
            // 一并填成空串 —— 而空串正好表示「还没判定过」，由
            // `backfillWorkCategories()` 补算。**不做「默认成 other」**：
            // 那会让老库在用户下一次扫描之前整库落进「其他」栏，
            // 看起来像分类功能坏了。
            await m.addColumn(mediaWorks, mediaWorks.category);
            diag.info('数据库', '索引库已升级到 v3（缩略图地址 + 媒体分类）');
          }
          if (from < 4) {
            // NULL 语义是「网盘还没给出实测尺寸」，不需要回填 ——
            // 而且**没法**回填：旧库里根本没有这个信息，只能等下次扫描。
            //
            // 代价要说清楚：升级后旧库里那些**文件名里没写分辨率**的条目
            // 仍然没有分辨率角标，直到用户重扫一次。这比「编一个值塞进去」
            // 诚实 —— 编出来的值会让人以为分辨率是从文件里读的。
            await m.addColumn(mediaItems, mediaItems.videoWidth);
            await m.addColumn(mediaItems, mediaItems.videoHeight);
            diag.info('数据库', '索引库已升级到 v4（实测视频尺寸）');
          }
          if (from < 5) {
            // NULL 语义是「这张封面不需要锚点（不是视频帧）或没有可用人脸框」，
            // 两种情况渲染时都退回画面正中，所以不需要回填。
            //
            // 同样**没法**回填：旧库里根本没存过人脸框，只能等下次扫描。
            // 代价是升级后封面暂时按画面正中裁 —— 竖版裁切只会保留约 37.5%
            // 的画面宽度，所以双人对谈镜头会裁到两人之间的空隙。重扫一次即好。
            await m.addColumn(mediaWorks, mediaWorks.posterFaceX);
            diag.info('数据库', '索引库已升级到 v5（封面人物锚点）');
          }
          if (from < 6) {
            await m.addColumn(mediaWorks, mediaWorks.lastModifiedAt);
            // ⚠️ 这一列**必须回填**，不能像前几版那样「等下次扫描」。
            //
            // 原因：它是**默认排序**（`WorkSort.recentModified`）的唯一依据。
            // 留成 NULL 的话，整个媒体库在这一列上没有可排序的值，
            // 用户升级后打开就是一屏按 tie-breaker 排的乱序 —— 看起来
            // 像「更新把这个功能做坏了」。而前面几列（`posterFaceX`、
            // `videoWidth`…）只是显示上的细节，缺了不影响列表能不能用。
            //
            // 好在**能回填**：`media_items.modifiedAt` 里就存着每集的网盘
            // 修改时间，取每个 group 的 MAX 即可，不需要碰网络。
            // 口径与 `WorkSeed.add()` 一致：sample/extra 也计入。
            await customStatement('''
              UPDATE media_works
              SET last_modified_at = (
                SELECT MAX(mi.modified_at)
                FROM media_items mi
                WHERE mi.group_key = media_works.key
              )
            ''');
            diag.info('数据库', '索引库已升级到 v6（最近修改时间，已从媒体项回填）');
          }
          if (from < 7) {
            await m.addColumn(mediaWorks, mediaWorks.firstSeenAt);
            // 这一列也**必须回填**：它决定「最近添加」排序。
            //
            // 留成 NULL 的话，选了「最近添加」排序的作品会全部垫底，
            // 而用户看不出是「新列还没值」还是「排序坏了」。
            //
            // 回填口径：取作品下所有文件的 `first_seen_at` 最小值
            // （最早入库的那一集）。一部剧可能分多次入库（先存了第一季、
            // 一个月后存第二季），取最小值能反映「这部作品最早什么时候
            // 出现在库里」。
            await customStatement('''
              UPDATE media_works
              SET first_seen_at = (
                SELECT MIN(mi.first_seen_at)
                FROM media_items mi
                WHERE mi.group_key = media_works.key
              )
            ''');
            diag.info('数据库', '索引库已升级到 v7（入库时间，已从媒体项回填）');
          }
          if (from < 8) {
            // 两个标记位都是 `DEFAULT false`，SQLite 的 `ADD COLUMN` 会把
            // 旧行一并填成 false —— 语义正好是「这两列都还没被用户手动改过」，
            // 不需要回填，也不需要额外的数据迁移。
            //
            // 老库里的分类 / 类型仍然是自动判定的结果，行为和升级前完全一致；
            // 用户手动改一次之后才会置位。
            await m.addColumn(mediaWorks, mediaWorks.categoryManual);
            await m.addColumn(mediaWorks, mediaWorks.genresManual);
            diag.info('数据库', '索引库已升级到 v8（手动分类 / 类型标记位）');
          }
          if (from < 9) {
            // 两列的 NULL 语义都是「这个文件没标部」，详情页据此**不画**
            // 「部」那一层 —— 所以不需要回填，旧库升级后的表现与升级前
            // 完全一致（平铺列表，只多了一次「没有部」的判定）。
            //
            // 也**没法**回填：部号是从文件名解析出来的，旧库里根本没存过，
            // 只能等下次扫描。代价是老作品暂时看不到「部」分层，重扫一次
            // 即好。这比「编一个部号塞进去」诚实 —— 编出来的值会让用户
            // 以为它是从文件名读出来的。
            await m.addColumn(mediaItems, mediaItems.part);
            await m.addColumn(mediaItems, mediaItems.partLabel);
            diag.info('数据库', '索引库已升级到 v9（分部：第X部 / 特别篇）');
          }
          if (from < 10) {
            await m.addColumn(mediaWorks, mediaWorks.seasonCount);
            // ⚠️ 这一列**必须回填**，和 `lastModifiedAt`（v6）同一条理由：
            // 它直接显示在卡片副标题上（「剧集 · 2023 · 3 季 · 24 集」）。
            // 留成 0 的话，升级后**所有**多季剧的「N 季」都会消失 ——
            // 用户看不出是「新列还没值」还是「这个功能没了」。
            //
            // 好在能回填：`media_items.season` 里就存着每集的季号，
            // 数一下去重个数即可，不需要碰网络。
            //
            // 口径与 `WorkSeed.seasonCount` 一致：只数 `> 0` 的季号
            // （`NULL` 和 `0` 都是「未标季」，不算一季）。
            await customStatement('''
              UPDATE media_works
              SET season_count = (
                SELECT COUNT(DISTINCT mi.season)
                FROM media_items mi
                WHERE mi.group_key = media_works.key
                  AND mi.season IS NOT NULL
                  AND mi.season > 0
              )
            ''');
            diag.info('数据库', '索引库已升级到 v10（季数，已从媒体项回填）');
          }
          if (from < 11) {
            // 新列 nullable，旧行的值是 NULL —— 而 NULL 的语义正好是
            // 「这一行没有被折叠进别处」，所以**不需要回填**，也不需要
            // 默认值：升级完所有作品都还是各自独立的，与升级前一致。
            await m.addColumn(mediaWorks, mediaWorks.mergedInto);
            diag.info('数据库', '索引库已升级到 v11（作品折叠标记）');
          }
          if (from < 12) {
            // 两列 nullable，旧行的值是 NULL —— 而 NULL 的语义正好是
            // 「这一部还没有片头标记」，**不需要回填**，也**没法**回填：
            // 片头是用户看片时手标的，旧库里根本没有这个信息。
            // 升级后的表现与升级前完全一致（只是多了一次「没有标记」的判定）。
            await m.addColumn(mediaWorks, mediaWorks.introStartMs);
            await m.addColumn(mediaWorks, mediaWorks.introEndMs);
            diag.info('数据库', '索引库已升级到 v12（手标片头区间）');
          }
          if (from < 13) {
            // 与 v3 的 `thumbUrl` 同一条理由：nullable，旧行的 NULL 语义
            // 正好是「没有可用人脸框」，渲染时退回画面正中，不需要回填。
            //
            // 也**没法**回填：人脸框是网盘列目录时随响应下发的（`DriveEntry`
            // 那一层），旧库里从没存过。代价是升级后老条目暂时按画面正中裁，
            // 重扫一次即好 —— 这比编一个 0.5 塞进去诚实（那会让人以为
            // 人脸真的在正中间）。
            //
            // 为什么文件级也要存一份：`posterFaceX`（作品级，v5）在刮到在线
            // 海报时会被**清成 NULL**（不同图不能共用锚点），而「自定义 →
            // 清掉刮削」之后封面要回落到网盘缩略图 —— 那一刻只能从**文件行**
            // 把锚点找回来。
            await m.addColumn(mediaItems, mediaItems.faceAnchorX);
            diag.info('数据库', '索引库已升级到 v13（文件级封面人物锚点）');
          }
          if (from < 14) {
            // 新表。旧库里没有任何偏好数据可搬（偏好是用户看片时点出来的，
            // 而旧版本根本不记），所以**不需要回填**：建一张空表，语义正好是
            // 「这些文件都还没记过偏好」，播放行为与升级前完全一致。
            //
            // ⚠️ 别在这里做「从全局设置回填一条默认偏好」这种事：那会让
            // 所有片子都突然多出一条「用户改过」的记录，而用户从没改过 ——
            // 后果是他之后在设置页改全局默认档位，已经播过的片子全部不跟随。
            await m.createTable(playbackPrefs);
            diag.info('数据库', '索引库已升级到 v14（逐文件播放偏好）');
          }
          if (from < 15) {
            // ⚠️ 这一版**必须回填**，与 v13 那种「没法回填、也不该编一个值」
            // 的列不同。
            //
            // 续播点是历史最大位置的**下界**：库里存着「看到 12 分钟」，
            // 就说明用户至少到过 12 分钟。不回填的话，升级后所有老条目在
            // 详情页都显示「没看过」—— 而它们其实看过，只是那一刻之前
            // 我们没记过这个量。
            //
            // 这只是下界、不是精确值（看完的那一集续播点已被清成 NULL，
            // 那一段进度找不回来）。取「已知的下界」比显示 0 诚实。
            await m.addColumn(mediaItems, mediaItems.maxPositionMs);
            await customStatement('''
              UPDATE media_items
              SET max_position_ms = resume_position_ms
              WHERE resume_position_ms IS NOT NULL
            ''');
            diag.info('数据库', '索引库已升级到 v15（历史最大播放位置，已从续播点回填下界）');
          }
          if (from < 16) {
            // 新表。旧库里没有任何下载记录可搬（下载记录是用户点出来的，
            // 而旧版本根本不记），所以**不需要回填**：建一张空表，语义正好是
            // 「还没有任何下载任务」。
            //
            // ⚠️ 别在这里「顺手把 media_items 里下过的东西补成一条已完成」：
            // 那些行没有本地目标路径（我们从来没记过），补出来的记录点「打开
            // 所在目录」会跳到一个不存在的位置 —— 一个凭空出现的坏按钮。
            await m.createTable(downloadTasks);
            diag.info('数据库', '索引库已升级到 v16（下载任务表）');
          }
          if (from < 17) {
            // ⛔ 这一版**不需要回填**，且**不该回填**。
            //
            // 四列的默认值（`followed = false` / `follow_started_at = NULL` /
            // `follow_checked_at = NULL` / `new_item_count = 0`）恰好表达
            // 「这部作品没在追剧」，所以升级后所有作品都是「没在追」——
            // 与升级前的行为完全一致（媒体库、排序、同步判据都不变）。
            //
            // ⚠️ 尤其**不要**「顺手把最近看过的作品标成追剧」：那会让用户
            // 升级后莫名其妙多出一批追剧条目，而他从没开过这个开关 ——
            // 而且这批条目会立刻开始发网盘请求。
            //
            // ⚠️ `follow_started_at` / `follow_checked_at` 留 NULL 是对的：
            // 用户第一次点「追剧」时才写 `follow_started_at = now`，
            // 那一刻之前入库的集**都不算新增**（`firstSeenAt < followStartedAt`）——
            // 这正是「刚开启追剧时不该把已有的 12 集全标成 NEW」。
            await m.addColumn(mediaWorks, mediaWorks.followed);
            await m.addColumn(mediaWorks, mediaWorks.followStartedAt);
            await m.addColumn(mediaWorks, mediaWorks.followCheckedAt);
            await m.addColumn(mediaWorks, mediaWorks.newItemCount);
            diag.info('数据库', '索引库已升级到 v17（追剧 / 更新提醒）');
          }
          if (from < 18) {
            // ⛔ 这一版**不需要回填**，也**没法**回填：学习结果是用户看片
            //    行为攒出来的，旧库里根本没有这个信息。
            //
            //    6 个新列的默认值（`NULL` / `NULL` / `NULL` / `NULL` / `0` /
            //    `NULL`）语义正好是「这部作品还没学过」⇒ 播放器回落到
            //    「文件章节 > 手标」的旧行为，与升级前完全一致。
            //
            //    ⚠️ 尤其**不要**「顺手把片长前 90 秒当成片头写进去」：
            //       那会让用户升级后看到一批**编出来的**片头，而播放器会
            //       照着它自动跳 —— 跳错位置比不跳糟得多，且不可逆。
            //
            //    新表 `skip_samples` 与 v14 / v16 同一种改动：旧库升级后是
            //    空的，语义正好是「还没有任何样本」。
            //
            // ⛔⛔ 走 [_ensureSchemaComplete] 而不是直接 `m.createTable` +
            //     `m.addColumn`：后者**不幂等**，而这条迁移会在一条真实路径上
            //     被重复触发（见那个方法的文档）。
            await _ensureSchemaComplete(m);
            diag.info('数据库', '索引库已升级到 v18（片头 / 片尾自动学习）');
          }
          if (from < 19) {
            // v19：`media_works.outro_offset_ms`（**手标**的片尾偏移）。
            //
            // ⛔ 同样**不回填**：`NULL` 的语义正是「用户还没标过片尾」⇒
            //    播放器回落到「只跳片头」的旧行为，与升级前完全一致。
            //    编一个片尾出来比不跳糟得多，且不可逆。
            //
            // ⛔⛔ 同样走 [_ensureSchemaComplete]（幂等），不直接 `m.addColumn`
            //     —— 理由与 v18 那条一字不差，见那个方法的文档。
            await _ensureSchemaComplete(m);
            diag.info('数据库', '索引库已升级到 v19（手标片尾偏移）');
          }
          if (to > schemaVersion) {
            // 留一个显式的分支而不是空实现：将来加列时这里就是唯一的落点，
            // 而空的 onUpgrade 会让「忘了写迁移」变成一个静默的数据损坏。
            diag.warn('数据库', '未预期的 schema 升级：$from → $to');
          }
        },
        beforeOpen: (details) async {
          // 外键在 SQLite 里默认是关的，必须每个连接显式打开。
          await customStatement('PRAGMA foreign_keys = ON');

          // ⛔⛔ **结构自检**（每次打开都跑，正常情况是零操作）。
          //
          // 为什么不能只靠 `onUpgrade`：它只在 `PRAGMA user_version` **小于**
          // 当前版本时才跑。而 `user_version` 是**可以被写小的** —— Android 端
          // `LibraryDb.ensureSchema` 每次打开都把 `user_version` 对齐到它自己
          // 那一版的常量（那是对的，它没有迁移、只补结构）。于是这条真实路径：
          //
          //     PC(v18) 导出备份 → 在**还没升级的**电视(v17)上恢复
          //       → 电视导出备份 → PC 恢复
          //
          // 落到 PC 手上的是「`user_version` = 17、但结构已经是 18」的库。
          // 只靠 `onUpgrade` 的话，这里会跑一遍 v18 迁移，而 SQLite 对
          // **已存在**的列直接报 `duplicate column name` ⇒ 恢复备份整个失败，
          // 用户看到的是「备份恢复不了」，而库文件其实已经换掉了。
          //
          // 所以这里**不信任 `user_version`**，拿 drift 的表定义当唯一真源
          // 逐表比对实际结构。将来再加列时自动受益：只要 `tables.dart` 里
          // 加了列，这里就会补上，不需要再写一遍。
          await _ensureSchemaComplete(Migrator(this));

          // ⚠️ **性能索引（幂等，每次打开都跑，正常是零操作）**。
          //
          // 2026-10-26 发现：给媒体库加「按网盘来源筛选」后，勾选来源时
          // `listWorks` 主查询从 ~10ms 暴涨到 **几十秒**（`countWorksByProvider`
          // 一次也 13s+）。根因是来源 / 搜索这两类过滤都靠一条**相关子查询**
          // 判断「这部作品名下（含被折叠进来的源）有没有来自某网盘的文件」，
          // 而 `media_items.group_key` 上**没有索引** —— 于是每条作品行都要把
          // `media_items` 整表扫一遍（O(作品数 × 文件数)）。这条索引让那条
          // 子查询从全扫描变成索引查找。
          //
          // 为什么**只**建这一个、不给 `media_works.merged_into` 也建：
          //   1. `media_works` 很小（几百~几千行），`owners` 子查询（`WHERE
          //      merged_into = t.key`）哪怕全扫描也 negligible，不是瓶颈；
          //   2. 更关键 —— 给某列建索引会**锁死该列**：将来若迁移 `DROP` 它，
          //      SQLite 直接报 `error in index … after drop column`。
          //      `db_migration_last_modified_test` 正是靠「手动 DROP 一列再验
          //      迁移补回来」来测迁移的，给 `merged_into` 建索引会让它炸。
          //      所以只索引 `media_items` 那两个基础列（v1 起就在、永不删除）。
          //
          // 这条索引**不改变表结构 / 列 / 数据**，所以不动 `schemaVersion`，
          // 也不影响 PC↔电视的备份恢复契约（备份只导数据行，不导索引）。
          // `IF NOT EXISTS` 保证新建库与旧库都只建一次。
          await customStatement(
            'CREATE INDEX IF NOT EXISTS idx_items_group_key_provider '
            'ON media_items(group_key, provider)',
          );

          // ⚠️ **数据修复（幂等，每次打开都跑，修好之后是零操作）**。
          //
          // v19 及更早的版本里，`markPlayed` 只写 `item.groupKey` 那一行
          // 作品。归一之后 `media_items.group_key` 仍指向**源**作品，而列表 /
          // 「最近播放」读的都是**目标**作品那一行 —— 于是「播了被折叠过的
          // 片子」时目标行的 `last_played_at` 一直不动，那部片要么根本不进
          // 最近播放，要么按一个很旧的时间排在后面（实测：目标行为 NULL、
          // 源行是昨晚 22:46）。
          //
          // 写路径与 `mergeWorksInto` 已经修好（见 `markPlayed`），这一条
          // 负责把**已经写坏的历史数据**补回来：把每个目标从它名下源作品
          // 里取最晚的一个播放时间。`WHERE` 只在「真的存在更晚的源行」时
          // 才命中，所以正常情况下不写任何一行。
          //
          // 为什么不升 `schemaVersion`：这是**数据**修复，不是表结构变化，
          // 不该动 PC↔电视的 schema 契约（见上面 v17 / v18 的跨端注释）。
          await customStatement('''
            UPDATE media_works SET last_played_at = (
              SELECT MAX(s.last_played_at) FROM media_works s
              WHERE s.merged_into = media_works.key
                AND s.last_played_at IS NOT NULL
            )
            WHERE merged_into IS NULL
              AND EXISTS (
                SELECT 1 FROM media_works s
                WHERE s.merged_into = media_works.key
                  AND s.last_played_at IS NOT NULL
                  AND (media_works.last_played_at IS NULL
                       OR s.last_played_at > media_works.last_played_at)
              )
          ''');

          // ⚠️ 这里的耗时**不是**「打开数据库花了多久」，而是「从申请打开到
          // 真正打开」—— `NativeDatabase.createInBackground` 是**懒**的，
          // 迁移与 `beforeOpen` 都发生在**第一次查询**时。所以这条记录要
          // 和紧随其后的第一条查询（启动时是 `backfillWorkCategories`）
          // 对着看，才能分清「开库+迁移」与「查询本身」各占多少。
          final since = _openRequestedAt;
          final extra = since == null
              ? ''
              : '：从申请打开起 '
                  '${DateTime.now().difference(since).inMilliseconds}ms'
                  '（含迁移，由第一次查询触发）';
          diag.debug('数据库', '索引库已打开（v${details.versionNow}）$extra');
        },
      );

  /// 把库里**缺失的表 / 列**补齐（幂等）。
  ///
  /// ## 只做三件事，且都不动数据
  ///
  ///   1. **缺表** → 按 `tables.dart` 的定义建（`createTable`）；
  ///   2. **缺列** → `ALTER TABLE … ADD COLUMN`；
  ///   3. 其余一律不碰 —— 不删表、不删列、不改类型、不改任何一行数据。
  ///
  /// 与 Android 端 `LibraryDb.ensureSchema` 是**同一件事、同一口径**，
  /// 两端的差异只有一处：那边补列时**故意去掉 `NOT NULL`**（SQLite 的
  /// `ADD COLUMN` 拒绝「`NOT NULL` 且无默认值」的列），这里则是失败后
  /// 打日志跳过 —— 结果一样（列名与类型齐了，跨端互操作就成立），
  /// 而日志更明确地指出是哪一列没能带上约束。
  ///
  /// ## 为什么幂等是硬要求
  ///
  /// `Migrator.addColumn` **不做存在性检查**（drift 2.31 实测：直接发
  /// `ALTER TABLE … ADD COLUMN`），列已存在时 SQLite 抛
  /// `duplicate column name`。而这条路径会被重复触发（见 `beforeOpen` 的
  /// 文档），所以必须先查 `PRAGMA table_info` 再决定加不加。
  Future<void> _ensureSchemaComplete(Migrator m) async {
    final tableRows = await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    ).get();
    final existingTables = {for (final r in tableRows) r.read<String>('name')};

    var created = 0;
    var added = 0;
    var failed = 0;

    for (final entity in allSchemaEntities.whereType<TableInfo>()) {
      final tableName = entity.actualTableName;
      if (!existingTables.contains(tableName)) {
        await m.createTable(entity);
        created++;
        continue;
      }

      final columnRows = await customSelect(
        'PRAGMA table_info("$tableName")',
      ).get();
      final existingColumns = {for (final r in columnRows) r.read<String>('name')};

      for (final column in entity.$columns) {
        if (existingColumns.contains(column.$name)) continue;
        try {
          await m.addColumn(entity, column);
          added++;
        } on Object catch (e) {
          // SQLite 拒绝给已有表加「`NOT NULL` 且无默认值」的列
          // （`first_seen_at` / `updated_at` 这类）。跨端互操作只认
          // **列名与类型**，少一个 `NOT NULL` 不影响读写 —— 但**不能静默**：
          // 打出来，将来排查时能看见是哪一列。
          failed++;
          diag.warn('数据库', '补列失败：$tableName.${column.$name}：$e');
        }
      }
    }

    if (created > 0 || added > 0 || failed > 0) {
      diag.info(
        '数据库',
        '结构自检：补建 $created 张表、$added 列'
        '${failed > 0 ? "，$failed 列失败" : ""}',
      );
    }
  }

  /// 清空全部索引数据（「重建媒体库」用）。
  ///
  /// ⚠️ 只清本地索引，**不动网盘**。
  Future<void> wipeIndex() async {
    await transaction(() async {
      await delete(subtitleRefs).go();
      await delete(mediaItems).go();
      await delete(mediaWorks).go();
      await delete(scanCursors).go();
    });
    diag.warn('数据库', '已清空本地索引（网盘侧未做任何改动）');
  }
}

/// 「申请打开索引库」的时刻。
///
/// 由 [AppDatabase.openFile] 写入 —— 启动与恢复备份两条路都经过它，所以
/// 这个时间戳永远是**这一次**申请的，不会把两次混在一起。
///
/// 用来在 `beforeOpen` 里算出「从申请到真正打开」的耗时 —— 库是**懒**打开的，
/// 这个差值才是用户等的那一段（含迁移），而它发生在第一次查询时。
DateTime? _openRequestedAt;

/// 打开（必要时创建）应用数据库文件。
///
/// 路径放在 `getApplicationSupportDirectory()` 下：那是 macOS/Windows/Linux
/// 上「应用自己的数据」的标准位置，且**不会被系统清理**（临时目录会）。
///
/// ⚠️ 这里**只申请、不真开**：`NativeDatabase.createInBackground` 是懒的，
/// 真正的打开/迁移要等第一次查询（见 `beforeOpen` 里那条日志）。
Future<AppDatabase> openAppDatabase() async {
  final dir = await getApplicationSupportDirectory();
  if (!await dir.exists()) await dir.create(recursive: true);
  final file = File(p.join(dir.path, 'cloudcine.sqlite'));
  diag.info('数据库', '索引库路径：${file.path}');
  return AppDatabase.openFile(file);
}
