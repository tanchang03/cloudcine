import 'dart:io';

import 'package:cloudcine/data/db/app_database.dart';
import 'package:cloudcine/data/db/media_repository_impl.dart';
import 'package:cloudcine/domain/adapters/media_repository.dart';
import 'package:cloudcine/domain/entities/drive_provider.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// 打开旧库时的**数据修复**：把源作品上的播放时间补到折叠目标上。
///
/// ## 这条修复为什么必须存在
///
/// 2026-12-01 用户报告「昨天看的《风中的火焰》不在最近播放里」。真库现场：
///
///   * `风中的火焰`（源行，`merged_into = 风中的火焰4k`）`last_played_at`
///     是昨晚 22:46；
///   * `风中的火焰4k`（目标行，列表里唯一可见的那一行）`last_played_at`
///     是 **NULL**。
///
/// 旧版 `markPlayed` 只写 `item.groupKey`（= 源行）。写路径已经在
/// `DriftMediaRepository.markPlayed` 里修好，但**用户库里已经写坏的数据**
/// 只能靠打开时这条幂等修复补回来 —— 否则升级之后那部片仍然不在列表里。
///
/// 这里刻意用**真的库文件 + close/reopen** 来测：修复写在
/// `AppDatabase.beforeOpen` 里，只在「打开一个已有库」时跑；`AppDatabase.memory()`
/// 建完之后再插数据是触发不到它的。
void main() {
  final now = DateTime(2026, 11, 30, 16, 4);
  final watched = DateTime(2026, 11, 30, 22, 46, 54);

  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('cloudcine_repair'));
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<AppDatabase> openFile(File file) async {
    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    return db;
  }

  Future<void> seedWork(
    AppDatabase db, {
    required String key,
    String? mergedInto,
    DateTime? lastPlayedAt,
  }) async {
    await db.into(db.mediaWorks).insert(
          MediaWorksCompanion.insert(
            key: key,
            provider: DriveProvider.quark.id,
            kind: 'episode',
            title: '风中的火焰',
            category: const Value('series'),
            source: 'local',
            mergedInto: Value(mergedInto),
            lastPlayedAt: Value(lastPlayedAt),
            updatedAt: now,
          ),
        );
  }

  test('重开旧库：源行的播放时间补到折叠目标上，那部片进入最近播放', () async {
    final file = File('${dir.path}/cloudcine.sqlite');

    // 第一步：造出「用户库里已经写坏」的状态。
    final seed = await openFile(file);
    await seedWork(seed, key: '风中的火焰4k');
    await seedWork(
      seed,
      key: '风中的火焰',
      mergedInto: '风中的火焰4k',
      lastPlayedAt: watched,
    );
    await seed.close();

    // 第二步：像正常启动一样重新打开 —— beforeOpen 的修复应当生效。
    final repo = DriftMediaRepository(await openFile(file));

    final target = await repo.workByKey('风中的火焰4k');
    expect(target!.lastPlayedAt, watched,
        reason: '目标行是列表里唯一可见的一行。它还是 NULL 的话，'
            '「最近播放」的筛选（`last_played_at IS NOT NULL`）会把这部片'
            '整个筛掉 —— 正是用户报的那一幕。');

    final recent = await repo.listWorks(
      playedOnly: true,
      sort: WorkSort.recentPlayed,
    );
    expect(recent.map((w) => w.key), ['风中的火焰4k']);
  });

  test('目标已经有更晚的播放时间 → 修复不往回退', () async {
    final file = File('${dir.path}/cloudcine.sqlite');

    final later = watched.add(const Duration(hours: 2));
    final seed = await openFile(file);
    await seedWork(seed, key: '风中的火焰4k', lastPlayedAt: later);
    await seedWork(
      seed,
      key: '风中的火焰',
      mergedInto: '风中的火焰4k',
      lastPlayedAt: watched,
    );
    await seed.close();

    final repo = DriftMediaRepository(await openFile(file));
    expect((await repo.workByKey('风中的火焰4k'))!.lastPlayedAt, later);
  });
}
