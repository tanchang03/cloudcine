import 'package:cloudcine/core/utils/filename_parser.dart';
import 'package:cloudcine/domain/entities/drive_provider.dart';
import 'package:cloudcine/domain/entities/media_item.dart';
import 'package:cloudcine/domain/services/work_branch_index.dart';
import 'package:flutter_test/flutter_test.dart';

/// 「同一部剧在两个版本目录里 → 一个作品、两条分支」的纯逻辑。
///
/// 现场（2026-12-08）：`/来自：分享/古·乐·风·华·录 (2026)/` 下有两个
/// `Season 1（…）` 目录，两版各 19 集。合并成一部作品之后，详情页按季分层
/// 会把两套 E01…E19 叠进同一格 —— 用户完全分不清哪一行是哪个版本。
void main() {
  final now = DateTime(2026, 12, 8);
  const parser = MediaFilenameParser();

  MediaItem item({
    required String fid,
    required String dir,
    required String groupKey,
    int? season,
    int? episode,
  }) {
    final name = 'S${season ?? 1}E${episode ?? 1}.mkv';
    return MediaItem(
      provider: DriveProvider.quark,
      fileId: fid,
      name: name,
      dirId: 'd1',
      dirPath: dir,
      groupKey: groupKey,
      kind: MediaKind.episode,
      season: season,
      episode: episode,
      firstSeenAt: now,
      updatedAt: now,
    );
  }

  group('同一父目录的两个版本目录', () {
    test('拆成两条分支，并标出「同季冲突」', () {
      final items = [
        for (var e = 1; e <= 3; e++)
          item(
            fid: 'dovi$e',
            dir: '/来自：分享/古·乐·风·华·录 (2026)/Season 1（DoVi)/',
            groupKey: 'season1dovi',
            season: 1,
            episode: e,
          ),
        for (var e = 1; e <= 3; e++)
          item(
            fid: 'hdr$e',
            dir: '/来自：分享/古·乐·风·华·录 (2026)/Season 1（HDR.Vivid.60fps）/',
            groupKey: 'season1hdrvivid60fps',
            season: 1,
            episode: e,
          ),
      ];

      // 合并之后两边的文件都归到目标作品 `season1dovi`。
      final index = WorkBranchIndex.build(
        items: items,
        workKeyOf: (_) => 'season1dovi',
      );

      final branches = index.branchesOf('season1dovi');
      expect(branches.length, 2, reason: '两个版本目录 = 两条分支');
      expect(
        index.hasVersionConflict('season1dovi'),
        isTrue,
        reason: '两条分支都声明第 1 季 ⇒ 同一季的两套压制，详情页要分开画',
      );
      expect(
        branches.map((b) => b.title),
        containsAll(['Season 1（DoVi)', 'Season 1（HDR.Vivid.60fps）']),
      );
      // 每一条分支只装自己目录里的文件 —— 混进去就等于没分开。
      for (final b in branches) {
        expect(b.items.every((i) => i.dirPath == b.dirs.first), isTrue);
        expect(b.items.length, 3);
      }
    });

    test('两个不同的季目录不算「版本冲突」', () {
      final items = [
        item(
          fid: 's1',
          dir: '/剧/第一季/',
          groupKey: '剧',
          season: 1,
          episode: 1,
        ),
        item(
          fid: 's2',
          dir: '/剧/第二季/',
          groupKey: '剧',
          season: 2,
          episode: 1,
        ),
      ];
      final index = WorkBranchIndex.build(items: items, workKeyOf: (_) => '剧');

      expect(index.branchesOf('剧').length, 2);
      expect(
        index.hasVersionConflict('剧'),
        isFalse,
        reason: '季号不同 ⇒ 只是不同季，交给季选择器分层，不该画「版」条',
      );
    });

    test('单目录作品只有一条分支，详情页不该画「版」条', () {
      final items = [
        item(fid: 'a', dir: '/剧/', groupKey: '剧', season: 1, episode: 1),
        item(fid: 'b', dir: '/剧/', groupKey: '剧', season: 1, episode: 2),
      ];
      final index = WorkBranchIndex.build(items: items, workKeyOf: (_) => '剧');
      expect(index.branchesOf('剧').length, 1);
      expect(index.hasVersionConflict('剧'), isFalse);
    });
  });

  group('分支里的条目顺序与 itemsForWork 一致', () {
    test('按「季 → 部 → 集」排，不按文件名', () {
      final items = [
        item(fid: 'e2', dir: '/剧/S01/', groupKey: '剧', season: 1, episode: 2),
        item(fid: 'e1', dir: '/剧/S01/', groupKey: '剧', season: 1, episode: 1),
        item(fid: 'e10', dir: '/剧/S01/', groupKey: '剧', season: 1, episode: 10),
      ];
      final index = WorkBranchIndex.build(items: items, workKeyOf: (_) => '剧');
      expect(
        index.branchesOf('剧').single.items.map((i) => i.episode),
        [1, 2, 10],
      );
    });
  });

  group('目录名里的季号', () {
    test('认得出带画质后缀的季目录', () {
      final items = [
        item(
          fid: 'a',
          dir: '/剧/Season 2（HDR）/',
          groupKey: '剧',
          season: 2,
          episode: 1,
        ),
      ];
      final index = WorkBranchIndex.build(items: items, workKeyOf: (_) => '剧');
      expect(index.branchesOf('剧').single.seasonNo, 2);
    });

    test('「剧名 + 季标记」不是季目录（它是作品名）', () {
      final items = [
        item(
          fid: 'a',
          dir: '/电影/指环王：力量之戒 S1(2022) 1080P/',
          groupKey: '剧',
          season: 1,
          episode: 1,
        ),
      ];
      final index = WorkBranchIndex.build(items: items, workKeyOf: (_) => '剧');
      expect(index.branchesOf('剧').single.seasonNo, isNull);
    });
  });

  // 防 IDE 把 parser 标成未使用（本文件刻意用真实文件名生成条目）。
  test('parser 可用', () => expect(parser.parse('S01E01.mkv').episode, 1));
}
