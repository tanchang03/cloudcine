import '../../core/utils/directory_title.dart';
import '../entities/media_item.dart';

/// 一部作品在某个网盘目录下的**分支**（用户眼里的「一卷 / 一版」）。
///
/// ## 它解决什么（2026-12-08 现场）
///
/// 用户把《古·乐·风·华·录》放成了两个版本目录：
///
/// ```
/// /来自：分享/古·乐·风·华·录 (2026)/Season 1（DoVi)/
/// /来自：分享/古·乐·风·华·录 (2026)/Season 1（HDR.Vivid.60fps）/
/// ```
///
/// 合并成一部作品之后，详情页按**季号**分层，两版的 `S01` 叠成同一格 ——
/// 「第 1 季」里出现两套 E01…E19，用户分不清哪一行是哪个版本。
///
/// 所以「同一部剧、但来自不同目录」在详情页要能**分开看**：这一层给出
/// 「有哪些分支、每一格叫什么」，详情页据此画一条「版」选择器。
class WorkBranch {
  const WorkBranch({
    required this.key,
    required this.title,
    required this.seasonNo,
    required this.dirs,
    required this.items,
  });

  /// 稳定键 = 这一分支的目录路径（带尾斜杠）。
  ///
  /// ⚠️ 不用 `group_key`：同一部剧的两个版本目录合并后可能共用同一个
  /// `group_key`（发现时被锚点统一），那样两个分支会撞键 —— 选中一个，
  /// 另一个也跟着亮。
  final String key;

  /// 显示名：目录末级名（`Season 1（DoVi)`）。用户认的就是它。
  final String title;

  /// 目录名里声明的季号（`Season 1（DoVi)` → 1）。认不出时为 `null`。
  ///
  /// 详情页靠它判断两个分支是不是**同一季的两套压制**：
  /// 两个都是 1 ⇒ 是「版本」；1 与 2 ⇒ 是不同季，交给季选择器。
  final int? seasonNo;

  /// 这一分支里的文件落在哪些目录（自然序，带尾斜杠）。
  final List<String> dirs;

  /// 全部条目，**已按「季 → 部 → 集」排序**（与 `itemsForWork` 同口径）。
  final List<MediaItem> items;

  @override
  String toString() =>
      'WorkBranch("$title", 季 $seasonNo, ${items.length} 项)';
}

/// 「同一部剧」的分支推断 —— **纯函数，不碰数据库**。
///
/// ## 判据
///
/// 同一部作品下，文件按「父目录 + 剧名（`DirectoryTitle`）」分组，组内再
/// **按目录**拆成一条条分支。
///
///   * `Season 1（DoVi)` 与 `Season 1（HDR）`：同一个父目录、同一个剧名、
///     目录名都声明第 1 季 ⇒ **两条分支，同季** ⇒ 详情页画「版」选择器；
///   * `/剧/第一季/` 与 `/剧/第二季/`：同父目录、同剧名，但季号不同
///     ⇒ 仍是两条分支，却**不是版本** —— 详情页照旧用季选择器分层，
///     不画「版」条（[WorkBranchIndex.hasVersionConflict] 区分这两种）。
///   * 跨**父目录**（`/来自：分享/剧/` 与 `/电影/剧（重制）/`）不在同一组，
///     自然分开。
///
/// ## 为什么按目录拆、而不是按季号拆
///
/// 按季号拆会把两个 `S01` 目录**合回一格** —— 那正是要修的问题。
/// 按目录拆的代价是「一个目录里混着两季」也会裂开，那种结构极少见，
/// 裂开之后用户仍能分别看到，比叠在一起好。
class WorkBranchIndex {
  const WorkBranchIndex._(this._byRoot, this._conflict);

  /// 作品根键 → 分支（按标题排序）。
  final Map<String, List<WorkBranch>> _byRoot;

  /// 作品根键 → 有没有「版本冲突」（同一季出现在两个目录里）。
  final Map<String, bool> _conflict;

  static const WorkBranchIndex empty = WorkBranchIndex._({}, {});

  List<WorkBranch> branchesOf(String workKey) => _byRoot[workKey] ?? const [];

  bool hasVersionConflict(String workKey) => _conflict[workKey] ?? false;

  bool get isEmpty => _byRoot.isEmpty;

  /// 从**媒体项**推出分支表。
  ///
  /// [workKeyOf] 把「文件行上的 `group_key`」翻译成「它现在属于哪部作品」
  /// （别名行返回它折进去的目标；查不到返回 `null`，那样的文件不参与）。
  static WorkBranchIndex build({
    required Iterable<MediaItem> items,
    required String? Function(String itemGroupKey) workKeyOf,
    String? Function(String dirPath)? seriesTitleOf,
  }) {
    final series = seriesTitleOf ?? DirectoryTitle.seriesTitleOf;

    // 1. 按「作品根 + 父目录 + 剧名」分组。
    final groups = <String, _Group>{};
    for (final item in items) {
      final root = workKeyOf(item.groupKey);
      if (root == null || root.isEmpty) continue;
      final dir = _norm(item.dirPath);
      final parent = _parentOf(dir);
      final name = series(dir);
      final id = '$root\u0000$parent\u0000${name ?? dir}';
      final g = groups.putIfAbsent(
        id,
        () => _Group(root: root, parent: parent, series: name ?? ''),
      );
      g.items.add(item);
      g.dirs.add(dir);
    }

    // 2. 每组按目录拆分支；同一季出现在两个目录里 = 版本冲突。
    final byRoot = <String, List<WorkBranch>>{};
    final conflict = <String, bool>{};
    for (final g in groups.values) {
      final parts = _splitByDir(g);
      final list = byRoot.putIfAbsent(g.root, () => <WorkBranch>[]);
      final seen = <int?>{};
      var overlapped = false;
      for (final p in parts) {
        final items = p.items.toList()..sort(_compareItems);
        final dirs = p.dirs.toList()..sort();
        final seasonNo = _seasonOfDir(dirs.isEmpty ? '' : dirs.first);
        if (!seen.add(seasonNo)) overlapped = true;
        list.add(
          WorkBranch(
            key: dirs.isEmpty ? g.series : dirs.first,
            title: _lastSegmentOf(dirs.isEmpty ? '' : dirs.first) ?? g.series,
            seasonNo: seasonNo,
            dirs: dirs,
            items: items,
          ),
        );
      }
      if (overlapped) conflict[g.root] = true;
    }
    for (final l in byRoot.values) {
      l.sort((a, b) => a.title.compareTo(b.title));
    }
    return WorkBranchIndex._(byRoot, conflict);
  }

  /// 组内按**目录**拆分支（理由见类文档）。
  static List<_Group> _splitByDir(_Group g) {
    final byDir = <String, _Group>{};
    for (final item in g.items) {
      final dir = _norm(item.dirPath);
      final sub = byDir.putIfAbsent(
        dir,
        () => _Group(root: g.root, parent: g.parent, series: g.series),
      );
      sub.items.add(item);
      sub.dirs.add(dir);
    }
    return byDir.values.toList();
  }

  /// 目录名里声明的季号：`Season 1（DoVi)` → 1、`第二季` → 2。
  ///
  /// 只认目录**末级**：`/剧/第一季/` 与 `/剧/第二季/` 要分别得到 1、2。
  static int? _seasonOfDir(String dir) {
    final name = _lastSegmentOf(dir);
    return name == null ? null : DirectoryTitle.seasonOf(name);
  }

  /// 与 `itemsForWork` 的排序**逐字一致**（季 → 部 → 集 → 名称）。
  static int _compareItems(MediaItem a, MediaItem b) {
    final s = (a.season ?? 0).compareTo(b.season ?? 0);
    if (s != 0) return s;
    final p = a.partOrder.compareTo(b.partOrder);
    if (p != 0) return p;
    final e = (a.episode ?? 0).compareTo(b.episode ?? 0);
    if (e != 0) return e;
    return a.name.compareTo(b.name);
  }

  static String _norm(String dirPath) {
    final t = dirPath.replaceAll(RegExp(r'/+$'), '');
    return t.isEmpty ? '/' : '$t/';
  }

  static String _parentOf(String dir) {
    final t = dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir;
    final idx = t.lastIndexOf('/');
    if (idx <= 0) return '/';
    return '${t.substring(0, idx)}/';
  }

  static String? _lastSegmentOf(String dir) {
    if (dir.isEmpty) return null;
    final t = dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir;
    final idx = t.lastIndexOf('/');
    final name = idx < 0 ? t : t.substring(idx + 1);
    return name.isEmpty ? null : name;
  }
}

class _Group {
  _Group({required this.root, required this.parent, required this.series});

  final String root;
  final String parent;
  final String series;
  final List<MediaItem> items = [];
  final Set<String> dirs = {};
}
