import 'package:cloudcine/core/utils/filename_parser.dart';
import 'package:cloudcine/data/db/app_database.dart';
import 'package:cloudcine/data/db/media_repository_impl.dart';
import 'package:cloudcine/domain/entities/drive_provider.dart';
import 'package:cloudcine/domain/entities/media_item.dart';
import 'package:cloudcine/domain/entities/media_work.dart';
import 'package:cloudcine/ui/pages/work_detail_page.dart';
import 'package:cloudcine/ui/providers/app_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// 详情页的「版」选择器 —— 同一部剧的两个版本目录必须能分开看。
///
/// 现场（2026-12-08）：`/来自：分享/古·乐·风·华·录 (2026)/` 下有两个
/// `Season 1（…）` 目录，各 19 集。合并成一部作品之后，如果只按季分层，
/// 两套 E01…E19 会叠进「第 1 季」同一格 —— 用户分不清哪一行是哪个版本。
void main() {
  final now = DateTime(2026, 12, 8);

  const doviDir = '/来自：分享/古·乐·风·华·录 (2026)/Season 1（DoVi)/';
  const hdrDir =
      '/来自：分享/古·乐·风·华·录 (2026)/Season 1（HDR.Vivid.60fps）/';

  MediaItem ep(String id, {required String dir, required int episode}) =>
      MediaItem(
        provider: DriveProvider.quark,
        fileId: id,
        name: 'S01E${episode.toString().padLeft(2, '0')}.mkv',
        dirId: 'd1',
        dirPath: dir,
        groupKey: 'season1dovi',
        kind: MediaKind.episode,
        title: '古乐风华录',
        season: 1,
        episode: episode,
        firstSeenAt: now,
        updatedAt: now,
      );

  Future<void> pumpDetail(WidgetTester tester) async {
    final db = AppDatabase.memory();
    addTearDown(db.close);
    final repo = DriftMediaRepository(db);
    await repo.upsertWorks([
      MediaWork(
        key: 'season1dovi',
        provider: DriveProvider.quark,
        kind: MediaKind.episode,
        title: '古乐风华录',
        updatedAt: now,
      ),
    ], now: now);
    await repo.upsertItems([
      ep('d1', dir: doviDir, episode: 1),
      ep('d2', dir: doviDir, episode: 2),
      ep('h1', dir: hdrDir, episode: 3),
      ep('h2', dir: hdrDir, episode: 4),
    ], now: now);

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        mediaRepositoryProvider.overrideWithValue(repo),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkDetailPage(workKey: 'season1dovi')),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('两个版本目录 → 出现「版」行，点一下真的换列表', (tester) async {
    await pumpDetail(tester);

    // 两条分支的目录名就是用户认得的「版」。
    expect(find.text('Season 1（DoVi)'), findsOneWidget);
    expect(find.text('Season 1（HDR.Vivid.60fps）'), findsOneWidget);

    // 默认跟着「点播放会播的那一条」所在的版（DoVi 的 E01）。
    expect(find.text('古乐风华录 S01E01'), findsOneWidget);
    expect(
      find.text('古乐风华录 S01E03'),
      findsNothing,
      reason: '两个版本的内容不该同时铺在一张列表里 —— 那正是用户分不清的根源',
    );

    await tester.tap(find.text('Season 1（HDR.Vivid.60fps）'));
    await tester.pumpAndSettle();

    expect(
      find.text('古乐风华录 S01E03'),
      findsOneWidget,
      reason: '点了另一个版列表却没换 —— 这个 chip 就只是个装饰',
    );
    expect(find.text('古乐风华录 S01E01'), findsNothing);
  });

  testWidgets('单目录作品不画「版」行（版式与改造前一致）', (tester) async {
    final db = AppDatabase.memory();
    addTearDown(db.close);
    final repo = DriftMediaRepository(db);
    await repo.upsertWorks([
      MediaWork(
        key: 'season1dovi',
        provider: DriveProvider.quark,
        kind: MediaKind.episode,
        title: '古乐风华录',
        updatedAt: now,
      ),
    ], now: now);
    await repo.upsertItems([
      ep('d1', dir: doviDir, episode: 1),
      ep('d2', dir: doviDir, episode: 2),
    ], now: now);

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        mediaRepositoryProvider.overrideWithValue(repo),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: WorkDetailPage(workKey: 'season1dovi')),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Season 1（DoVi)'),
      findsNothing,
      reason: '只有一个版时画选择器只是噪音',
    );
  });
}
