import 'dart:io';

import 'package:cloudcine/core/utils/filename_parser.dart';
import 'package:cloudcine/data/db/app_database.dart';
import 'package:cloudcine/data/db/media_repository_impl.dart';
import 'package:cloudcine/data/db/progress_store.dart';
import 'package:cloudcine/domain/entities/drive_provider.dart';
import 'package:cloudcine/domain/entities/media_item.dart';
import 'package:cloudcine/domain/entities/media_work.dart';
import 'package:cloudcine/domain/services/playback_progress.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// 「清理播放进度」的**落库链路**。
///
/// 这条链有三个静默的错法：
///
///   1. 只清 `media_items` 三列、不写独立进度库的墓碑 —— 下一轮同步会把
///      网盘上的旧进度合回来，用户点「清理」半小时后又看到进度条满了；
///   2. 清完「已看」标记却不重算 `media_works.last_played_at` —— 海报墙里
///      这部剧还挂在原来的「最近播放」时间点上；
///   3. `clearPlayed: false` 时误清 `last_played_at` —— 只想清进度条的人，
///      追剧 NEW 会重新冒出来。
///
/// 下面每一条断言都对着其中一种。
void main() {
  late Directory dir;
  late AppDatabase db;
  late ProgressStore store;
  late DriftMediaRepository repo;

  final now = DateTime(2026, 12, 9, 12);

  setUp(() {
    dir = Directory.systemTemp.createTempSync('cloudcine_clear_progress');
    db = AppDatabase(NativeDatabase.memory());
    store = ProgressStore(
      filePath: '${dir.path}${Platform.pathSeparator}${ProgressStore.fileName}',
      flushDelay: const Duration(hours: 1),
    );
    repo = DriftMediaRepository(db, progress: store);
  });

  tearDown(() async {
    await db.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  MediaItem item(String fileId, {int episode = 1}) => MediaItem(
    provider: DriveProvider.quark,
    fileId: fileId,
    name: '$fileId.mkv',
    dirId: 'd1',
    dirPath: '/剧集/测试剧/',
    groupKey: '测试剧',
    kind: MediaKind.episode,
    title: '测试剧',
    season: 1,
    episode: episode,
    durationMs: 60 * 60 * 1000,
    firstSeenAt: now,
    updatedAt: now,
  );

  Future<void> seed() async {
    await repo.upsertWorks([
      MediaWork(
        key: '测试剧',
        provider: DriveProvider.quark,
        kind: MediaKind.episode,
        title: '测试剧',
        updatedAt: now,
      ),
    ], now: now);
    await repo.upsertItems([
      item('e1', episode: 1),
      item('e2', episode: 2),
    ], now: now);
    await store.load();
  }

  Future<void> playBoth() async {
    for (final id in ['quark:e1', 'quark:e2']) {
      await repo.saveResumePosition(id, const Duration(minutes: 5));
      await repo.saveMaxPosition(id, const Duration(minutes: 30));
      await repo.markPlayed(id, now);
    }
    await store.flush();
  }

  Future<Map<String, List<int?>>> columns() async {
    final rows = await db.select(db.mediaItems).get();
    return {
      for (final r in rows)
        r.id: [
          r.resumePositionMs,
          r.maxPositionMs,
          r.lastPlayedAt?.millisecondsSinceEpoch,
        ],
    };
  }

  test('默认清除：续播点 / 历史位置 / 已看标记都归零，并留下墓碑', () async {
    await seed();
    await playBoth();

    await repo.clearPlaybackProgress(['quark:e1']);

    final cols = await columns();
    expect(cols['quark:e1'], [null, null, null]);
    expect(cols['quark:e2']![0], 5 * 60 * 1000, reason: '没勾的那一集不该动');

    final entry = store.book['quark:e1'];
    expect(entry, isNotNull);
    expect(entry!.isCleared, isTrue);
    expect(entry.resumeMs, isNull);
    expect(entry.maxMs, isNull);
    expect(entry.playedAtSec, isNull);

    final work = await repo.workByKey('测试剧');
    expect(work!.lastPlayedAt, isNotNull, reason: '还有 e2 看过，作品级「最近播放」不该被清空');
  });

  test('只清进度条：保留已看标记与作品最近播放时间', () async {
    await seed();
    await playBoth();

    await repo.clearPlaybackProgress(['quark:e1'], clearPlayed: false);

    final cols = await columns();
    expect(cols['quark:e1']![0], isNull);
    expect(cols['quark:e1']![1], isNull);
    expect(cols['quark:e1']![2], isNotNull, reason: '已看标记必须保留');

    final entry = store.book['quark:e1']!;
    expect(entry.isCleared, isTrue);
    expect(entry.playedAtSec, isNotNull);
  });

  test('只清进度条 + 本机没播过：仍保留远程的已看时间', () async {
    await seed();

    // 本机从没播过 e1，但另一台设备播过。
    await repo.clearPlaybackProgress(['quark:e1'], clearPlayed: false);
    final remote = ProgressBook({
      'quark:e1': ProgressEntry(
        resumeMs: 60_000,
        maxMs: 600_000,
        playedAtSec: now.millisecondsSinceEpoch ~/ 1000,
        updatedAtSec: now.millisecondsSinceEpoch ~/ 1000,
      ),
    });

    await store.mergeFrom(remote);
    await repo.applyProgressSnapshot(store.book);

    final cols = await columns();
    expect(cols['quark:e1']![0], isNull, reason: '续播点被墓碑清掉');
    expect(cols['quark:e1']![1], isNull, reason: '历史位置被墓碑清掉');
    expect(
      cols['quark:e1']![2],
      now.millisecondsSinceEpoch,
      reason: '`clearedKeepsPlayed` 必须保住远程带过来的已看时间',
    );
  });

  test('⛔ 下一轮同步合进远程旧进度，也不会把清掉的进度带回来', () async {
    await seed();
    await playBoth();

    // 网盘上那份（清理之前上传的）还带着 e1 的旧进度。
    final remote = ProgressBook({
      'quark:e1': ProgressEntry(
        resumeMs: 5 * 60 * 1000,
        maxMs: 30 * 60 * 1000,
        playedAtSec: now.millisecondsSinceEpoch ~/ 1000,
        updatedAtSec: now.millisecondsSinceEpoch ~/ 1000,
      ),
    });

    await repo.clearPlaybackProgress(['quark:e1']);

    // 模拟同步：下载 → 合并 → 回填。
    await store.mergeFrom(remote);
    await repo.applyProgressSnapshot(store.book);

    final cols = await columns();
    expect(cols['quark:e1'], [
      null,
      null,
      null,
    ], reason: '墓碑必须赢过网盘上的旧进度；否则「清理」半小时后自己回来');
  });
}
