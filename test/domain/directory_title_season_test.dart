import 'package:cloudcine/core/utils/directory_anchor.dart';
import 'package:cloudcine/core/utils/directory_title.dart';
import 'package:cloudcine/core/utils/filename_parser.dart';
import 'package:flutter_test/flutter_test.dart';

/// 目录名 → 作品名的判据（`DirectoryTitle`）。
///
/// ## 为什么这几条要单独钉住
///
/// 「这段目录名是不是容器」这条判断一旦判错，后果是**静默**的：
///
///   * 把**季目录**当成作品名 → 库里凭空长出一部《Season 1 DoVi》，
///     而它所在的那部剧被拆成一个版本一格；
///   * 把**作品名**当成容器 → 那个目录里的文件被归到上一级目录，
///     用户看到的是「集数跑到了别的剧下面」。
///
/// 两种都不会报错，只会让海报墙上多/少几格。所以这里用现场目录名穷举。
void main() {
  group('季目录（带画质 / 版本后缀）是容器，不是作品名', () {
    // 2026-12-08 现场：一部剧的网盘结构是
    //   /来自：分享/古·乐·风·华·录 (2026)/Season 1（DoVi)/
    //   /来自：分享/古·乐·风·华·录 (2026)/Season 1（HDR.Vivid.60fps）/
    // 上一版把它们当成了两个作品名。
    const seasonDirs = [
      'Season 1（DoVi)',
      'Season 1（HDR.Vivid.60fps）',
      'Season 1',
      'Season 2 4K',
      'S01 1080P',
      'S02 HDR',
      'S 3 2160p',
      '第1季 4K',
      '第 2 季 HDR',
      'Season 1 DV',
      'season 1 60fps',
    ];

    for (final name in seasonDirs) {
      test('「$name」→ 容器', () {
        expect(
          DirectoryTitle.isContainerSegment(name),
          isTrue,
          reason: '判成作品名的后果是《$name》成为一部独立作品 —— '
              '而它只是那部剧的一个版本目录。',
        );
      });
    }

    test('整条路径上取到的作品名是上一级那个真正的剧名', () {
      expect(
        DirectoryTitle.seriesTitleOf(
          '/来自：分享/古·乐·风·华·录 (2026)/Season 1（DoVi)/',
        ),
        startsWith('古·乐·风·华·录'),
      );
      expect(
        DirectoryTitle.seriesTitleOf(
          '/来自：分享/古·乐·风·华·录 (2026)/Season 1（HDR.Vivid.60fps）/',
        ),
        startsWith('古·乐·风·华·录'),
      );
    });
  });

  group('真正的作品名不会被当成季目录', () {
    const names = [
      '古·乐·风·华·录 (2026)',
      '指环王：力量之戒 第一季 The Lord of the Rings The Rings of Power Season 1 (2022)',
      'S01 师父领进门',
      '光环 第一季 Halo Season 1 (2022)',
      'Season of the Witch (2023)',
      '黑岛监狱',
    ];

    for (final name in names) {
      test('「$name」→ 不是容器', () {
        expect(
          DirectoryTitle.isContainerSegment(name),
          isFalse,
          reason: '把它当容器的后果是这一层的文件被归到上一级 —— '
              '而上一级往往是一个叫「来自：分享」的平铺目录。',
        );
      });
    }
  });

  group('端到端：同一个剧的两个版本目录归到同一部作品', () {
    const parser = MediaFilenameParser();

    test('两个 Season 目录下的 S01E01 作品键一致，且源自剧名', () {
      const root = '/来自：分享/古·乐·风·华·录 (2026)';
      final dovi = parser.parse(
        'S01E01.2026.2160p.WEB-DL.DV.H.265.10bit.DDP5.1.mkv',
        dirPath: '$root/Season 1（DoVi)/',
      );
      final hdr = parser.parse(
        'S01E01.2026.2160p.60fps.WEB-DL.HDR.Vivid.H.265.10bit.DDP5.1.mkv',
        dirPath: '$root/Season 1（HDR.Vivid.60fps）/',
      );

      expect(
        hdr.groupKey,
        dovi.groupKey,
        reason: '两个版本目录是同一部剧的两个画质版本。键不同会在列表里'
            '出现两个「Season 1」格子，而它们只是同一部片的两种压制。',
      );
      expect(
        dovi.groupKey,
        isNot(contains('season1')),
        reason: '键名来自季目录说明又把它当作品名了：${dovi.groupKey}',
      );
      expect(dovi.kind, MediaKind.episode);
    });

    test('季集号保留：文件名里的 S01E05 就是第 1 季第 5 集', () {
      const root = '/来自：分享/古·乐·风·华·录 (2026)';
      final item = parser.parse(
        'S01E05.2026.2160p.WEB-DL.DV.H.265.10bit.DDP5.1.mkv',
        dirPath: '$root/Season 1（DoVi)/',
      );
      // ⛔ 这里曾经是 null/null：目录级归组为了防「E6 故障代码」把季集号
      //    一并抹掉。后果是 19 集全部掉进「未标季」，按文件名排 ——
      //    用户既看不出第几集，也分不清两版。
      expect(item.season, 1);
      expect(item.episode, 5);
      expect(item.episodeLabel, 'S01E05');
    });

    test('只写在目录上的季号也认：/剧/第三季/01.mp4', () {
      final item = parser.parse('01.mp4', dirPath: '/来自：分享/某剧/第三季/');
      expect(item.season, 3);
      expect(item.groupKey, isNot(contains('第三季')));
    });

    test('E6 故障代码仍然不会被当成集号（事故守卫）', () {
      final item = parser.parse(
        '182.格力空调显示E6如何维修.mp4',
        dirPath: '/来自：分享/姜松《家电维修视频教程》/',
      );
      expect(item.episode, isNull);
      expect(item.kind, MediaKind.episode);
    });

    test('重扫已合并的作品时，锚点把它留在原来的作品键上', () {
      // 现场：库里已经是 `season1dovi`（19 集 + 被折叠进来的 19 集）。
      // 用户点「发现全部」重扫时，如果按新规则重算归组键，会冒出第三部作品。
      const root = '/来自：分享/古·乐·风·华·录 (2026)';
      final anchors = DirectoryAnchorIndex.of([
        AnchorWork(
          key: 'season1dovi',
          title: '古乐风华录',
          kind: MediaKind.episode,
          isAlias: false,
          dirs: {'$root/Season 1（DoVi)/', '$root/Season 1（HDR.Vivid.60fps）/'},
        ),
      ]);

      for (final dir in [
        '$root/Season 1（DoVi)/',
        '$root/Season 1（HDR.Vivid.60fps）',
      ]) {
        final item = parser.parse(
          'S01E01.2026.2160p.WEB-DL.DV.H.265.10bit.DDP5.1.mkv',
          dirPath: dir,
          anchors: anchors,
        );
        expect(
          item.groupKey,
          'season1dovi',
          reason: '重扫不能把已经合并好的作品再拆开（目录 $dir）',
        );
        expect(item.season, 1);
        expect(item.episode, 1);
      }
    });
  });
}
