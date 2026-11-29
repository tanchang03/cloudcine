import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../domain/entities/media_item.dart';
import '../../domain/services/library_presence.dart';
import '../providers/auth_providers.dart';
import '../providers/library_presence_providers.dart';
import '../providers/library_providers.dart';
import '../providers/scan_providers.dart';
import '../theme/app_theme.dart';
import '../widgets/common_widgets.dart';
import '../widgets/drive_tabs.dart';
import '../widgets/tv_affordance.dart';

/// 「检查失效文件」页。
///
/// ## 它解决的是哪一种「打不开」
///
/// 媒体库是网盘的一面索引：它记的是「上次扫描时哪个目录下有个什么文件」。
/// 用户随后在网盘客户端里删掉那些文件，索引不会知道 —— 海报还挂着，点下去
/// 才发现播不了。已有的处置入口是**播放失败时**那个「要移除吗」的弹窗，
/// 但那要用户一个个去点。
///
/// 这一页把同一件事变成**主动检查**：列一遍库里涉及到的目录，对比网盘上
/// 现在有什么，再把「原目录里找不到」的那几个逐个确认（见
/// `LibraryPresenceChecker` 的两阶段说明）。
///
/// ## 三个界面必须说清楚的事实
///
///   1. **全程只读网盘**。用户看到「检查」两个字会担心它动自己的文件，
///      而这里一个写请求都不发；
///   2. **不会因为网络错误误删**。只有服务端明确回「没有这个 fid」才算失效，
///      列目录失败的目录整批跳过、并在结果里说出来；
///   3. **移除的只是本地索引**。网盘上本来就已经没有那些文件了，这一步
///      不可能丢东西 —— 反过来说，它也不释放任何网盘空间。
class PresenceCheckPage extends ConsumerWidget {
  const PresenceCheckPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(libraryPresenceControllerProvider);
    final connected = ref.watch(connectedDrivesProvider);
    // 与扫描页共用同一个「查哪一家」：两处各算一遍的话，用户在扫描页选了
    // 百度、来这里却查了夸克，那种不一致最难解释。
    final drive = ref.watch(scanDriveProvider);
    final stats = ref.watch(libraryStatsProvider).valueOrNull;

    final canStart = !state.busy && connected.isNotEmpty;

    // ⛔ 这是一条**壳外**的整幅页（`/presence` 在 `StatefulShellRoute` 之外），
    //    所以它自己要有 Scaffold、自己让开过扫描区、自己给返回键 ——
    //    `AppShell` 那层内边距与侧栏在这里都不存在。
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Padding(
        padding: AppTheme.safeAreaInsets(context),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 14, 0),
              child: Row(
                children: [
                  // TV 上没有 hover：纯图标按钮必须补文字标签，否则就是一个
                  // 含义不明的箭头。
                  TvIconLabel(
                    label: '返回',
                    child: IconButton(
                      onPressed: () => context.pop(),
                      iconSize: 18,
                      tooltip: '返回',
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Text(
                    '检查失效文件',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.text,
                    ),
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      '对比网盘上的实时目录与本地媒体库',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: AppTheme.dim),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(bottom: 32),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 22),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SectionCard(
                        title: '这项检查做什么',
                        description: '媒体库只是网盘的一份索引 —— 你在网盘客户端里删掉'
                            '文件，它不会自己知道。这一页会列一遍库里涉及到的目录，'
                            '把「网盘上已经没有」的文件找出来。',
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: const [
                            _FactRow(
                              icon: Icons.visibility_outlined,
                              text: '全程只读：只列目录、取一次播放直链做确认，'
                                  '不会修改或删除网盘上的任何文件。',
                            ),
                            _FactRow(
                              icon: Icons.verified_outlined,
                              text: '只有网盘明确回「没有这个文件」才算失效；'
                                  '断网、限流、权限不足一律不算，宁可这次不下结论。',
                            ),
                            _FactRow(
                              icon: Icons.travel_explore_rounded,
                              text: '在网盘里被挪到别的目录的文件不算失效 —— '
                                  '它会再确认一次，还播得了就留在库里。',
                            ),
                            _FactRow(
                              icon: Icons.timer_outlined,
                              text: '耗时与库里的目录数成正比（每个目录一次请求，'
                                  '按设置的请求间隔节流）。几百个目录通常要几分钟。',
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      DriveTabs(
                        drives: connected,
                        selected: drive,
                        enabled: !state.busy,
                        label: '检查',
                        onChanged: (p) => ref
                            .read(scanDriveChoiceProvider.notifier)
                            .select(p),
                      ),
                      if (connected.length > 1) const SizedBox(height: 14),
                      Row(
                        children: [
                          FilledButton.icon(
                            onPressed: canStart
                                ? () => ref
                                    .read(
                                      libraryPresenceControllerProvider
                                          .notifier,
                                    )
                                    .start(provider: drive)
                                : null,
                            style: FilledButton.styleFrom(
                              backgroundColor: AppTheme.accent,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 13,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(9),
                              ),
                            ),
                            icon: const Icon(
                              Icons.travel_explore_rounded,
                              size: 18,
                            ),
                            label: Text(
                              state.running ? '正在检查…' : '开始检查',
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          if (state.running)
                            OutlinedButton.icon(
                              onPressed: () => ref
                                  .read(
                                    libraryPresenceControllerProvider.notifier,
                                  )
                                  .cancel(),
                              icon: const Icon(Icons.stop_rounded, size: 17),
                              label: const Text('停止'),
                            ),
                          const Spacer(),
                          if (stats != null)
                            Text(
                              '库内 ${stats.items} 个视频 · ${stats.works} 部作品',
                              style: const TextStyle(
                                fontSize: 11.5,
                                color: AppTheme.dim,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      if (state.running && state.progress != null)
                        _ProgressCard(progress: state.progress!),
                      if (state.error != null)
                        EmptyState(
                          icon: Icons.error_outline_rounded,
                          danger: true,
                          title: '检查没能完成',
                          body: state.error,
                          actionLabel: '重试',
                          onAction: canStart
                              ? () => ref
                                  .read(
                                    libraryPresenceControllerProvider.notifier,
                                  )
                                  .start(provider: drive)
                              : null,
                        ),
                      if (!state.running && state.outcome != null)
                        _ResultCard(
                          state: state,
                          onRemove: () => _confirmRemove(context, ref, state),
                          onRecheck: canStart
                              ? () => ref
                                  .read(
                                    libraryPresenceControllerProvider.notifier,
                                  )
                                  .start(provider: drive)
                              : null,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 移除前的二次确认。
  ///
  /// ⛔ 这一步不能省，也不能写成「已经删了，撤销？」：删掉的索引行要回来
  /// 只能重新扫描一遍网盘（几分钟到几十分钟）。确认框里同时要说清
  /// **不会动网盘**，否则用户会以为自己在删网盘上的文件而不敢按。
  static Future<void> _confirmRemove(
    BuildContext context,
    WidgetRef ref,
    LibraryPresenceState state,
  ) async {
    final outcome = state.outcome;
    if (outcome == null || outcome.missing.isEmpty) return;

    final count = outcome.missing.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppTheme.panel,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: AppTheme.line),
        ),
        title: Row(
          children: const [
            Icon(Icons.link_off_rounded, size: 20, color: AppTheme.warn),
            SizedBox(width: 8),
            Text('从媒体库移除？', style: TextStyle(fontSize: 15)),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 430),
          child: Text(
            '这 $count 个文件已经不在网盘上了。要把它们的索引从媒体库里移除吗？\n\n'
            '只影响本应用的媒体库，不会动网盘上的任何文件（那些文件本来就没了，'
            '所以也不会释放网盘空间）。移除之后要回来，得重新扫描一次网盘。',
            style: const TextStyle(
              fontSize: 12.5,
              height: 1.7,
              color: AppTheme.muted,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('暂不处理'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
            child: Text('移除 $count 个'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;

    final removed =
        await ref.read(libraryPresenceControllerProvider.notifier).removeMissing();
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已从媒体库移除 $removed 个文件'),
      ),
    );
  }
}

/// 说明区里的一条事实。
class _FactRow extends StatelessWidget {
  const _FactRow({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 14, color: AppTheme.dim),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.7,
                color: AppTheme.muted,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 检查中的实时进度。
class _ProgressCard extends StatelessWidget {
  const _ProgressCard({required this.progress});

  final PresenceCheckProgress progress;

  @override
  Widget build(BuildContext context) {
    // 两阶段的进度**不能共用一个分母**：第一阶段是目录，第二阶段是候选
    // 文件。第二阶段通常只有几个，用目录数做分母会显示成「100% 卡住不动」。
    final double? value;
    if (progress.confirming) {
      value = progress.totalFiles == 0
          ? null
          : (progress.checkedFiles / progress.totalFiles).clamp(0.0, 1.0);
    } else {
      value = progress.totalDirs == 0
          ? null
          : (progress.listedDirs / progress.totalDirs).clamp(0.0, 1.0);
    }

    return SectionCard(
      title: progress.confirming ? '正在逐个确认' : '正在列网盘目录',
      description: progress.confirming
          ? '原目录里没找到的文件，正在逐个问网盘「这个文件还在吗」。'
          : '先把库里涉及到的目录列一遍。这一步的耗时与目录数成正比。',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LinearProgressIndicator(
            value: value,
            minHeight: 4,
            backgroundColor: AppTheme.panel3,
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              _Metric(
                label: '已列目录',
                value: '${progress.listedDirs}/${progress.totalDirs}',
              ),
              _Metric(
                label: '已查文件',
                value: '${progress.checkedFiles}/${progress.totalFiles}',
              ),
              _Metric(
                label: '已确认失效',
                value: '${progress.missingFiles}',
                color: progress.missingFiles > 0 ? AppTheme.warn : null,
              ),
            ],
          ),
          if (progress.currentPath != null &&
              progress.currentPath!.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              progress.currentPath!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTheme.mono,
            ),
          ],
        ],
      ),
    );
  }
}

/// 结果卡片：没找到 / 找到了 N 个 / 没查完。
class _ResultCard extends StatelessWidget {
  const _ResultCard({
    required this.state,
    required this.onRemove,
    required this.onRecheck,
  });

  final LibraryPresenceState state;
  final VoidCallback onRemove;
  final VoidCallback? onRecheck;

  @override
  Widget build(BuildContext context) {
    final outcome = state.outcome!;
    final missing = outcome.missing;
    final removed = state.removed;

    // 已经移除过（或本来就一条没有）⇒ 只剩一句结论。
    if (missing.isEmpty) {
      final clean = outcome.isExhaustive;
      return SectionCard(
        title: removed > 0
            ? '已移除 $removed 个失效文件'
            : (clean ? '媒体库和网盘一致' : '这次没查全'),
        description: removed > 0
            ? '它们的索引已经不在媒体库里了。网盘上没有这些文件，'
                '所以这一步没有释放任何网盘空间。'
            : outcome.cleanLabel,
        child: Row(
          children: [
            _Metric(label: '已查文件', value: '${outcome.checkedFiles}'),
            _Metric(label: '已列目录', value: '${outcome.checkedDirs}'),
            if (outcome.skippedDirs > 0)
              _Metric(
                label: '跳过的目录',
                value: '${outcome.skippedDirs}',
                color: AppTheme.warn,
              ),
            if (outcome.unknownFiles > 0)
              _Metric(
                label: '无法确认',
                value: '${outcome.unknownFiles}',
                color: AppTheme.warn,
              ),
          ],
        ),
      );
    }

    return SectionCard(
      title: '找到 ${missing.length} 个失效文件',
      description: '这些文件在网盘上已经不存在了（服务端明确回「没有这个文件」）。'
          '${outcome.missingBytes > 0 ? "清单里的文件共 ${formatBytes(outcome.missingBytes)}。" : ""}'
          '它们现在只是媒体库里的一条死索引 —— 点开只会报「文件打不开了」。',
      trailing: onRecheck == null
          ? null
          : TextButton.icon(
              onPressed: onRecheck,
              icon: const Icon(Icons.refresh_rounded, size: 15),
              label: const Text('再检查一次'),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _MissingList(items: missing),
          const SizedBox(height: 14),
          Row(
            children: [
              FilledButton.icon(
                onPressed: state.removing ? null : onRemove,
                style: FilledButton.styleFrom(backgroundColor: AppTheme.danger),
                icon: state.removing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 1.8),
                      )
                    : const Icon(Icons.delete_sweep_rounded, size: 17),
                label: Text('从媒体库移除这 ${missing.length} 个'),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Text(
                  '只删本地索引，不动网盘上的文件。',
                  style: TextStyle(fontSize: 11, color: AppTheme.dim),
                ),
              ),
            ],
          ),
          if (outcome.skippedDirs > 0 || outcome.unknownFiles > 0) ...[
            const SizedBox(height: 10),
            Text(
              '注意：这次有 ${outcome.skippedDirs} 个目录没列成功、'
              '${outcome.unknownFiles} 个文件无法确认，'
              '它们不在上面的清单里，也没有被判定为失效。',
              style: const TextStyle(
                fontSize: 11,
                height: 1.6,
                color: AppTheme.warn,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 失效清单。
///
/// ⚠️ 一次只渲染前 [maxRows] 条：几千行 `Column` 会让整页构建卡住几秒。
/// 超出部分给一句提示 —— 用户真正要看的是「有哪几部」，而不是逐行核对
/// 三千个文件名。
class _MissingList extends StatelessWidget {
  const _MissingList({required this.items});

  final List<MediaItem> items;

  static const int maxRows = 200;

  @override
  Widget build(BuildContext context) {
    final shown = items.take(maxRows).toList(growable: false);
    return Container(
      decoration: BoxDecoration(
        color: AppTheme.panel2,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < shown.length; i++) ...[
            if (i > 0) const Divider(height: 1, color: AppTheme.line),
            _MissingRow(item: shown[i]),
          ],
          if (items.length > shown.length)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              child: Text(
                '还有 ${items.length - shown.length} 个未显示'
                '（点下面的按钮会一起移除）。',
                style: const TextStyle(fontSize: 11, color: AppTheme.dim),
              ),
            ),
        ],
      ),
    );
  }
}

class _MissingRow extends StatelessWidget {
  const _MissingRow({required this.item});

  final MediaItem item;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  item.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: AppTheme.text,
                  ),
                ),
              ),
              if (item.sizeBytes != null) ...[
                const SizedBox(width: 10),
                Text(
                  formatBytes(item.sizeBytes!),
                  style: const TextStyle(fontSize: 10.5, color: AppTheme.dim),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          Text(
            item.netdiskPath,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 10.5,
              height: 1.5,
              fontFamily: 'Menlo',
              color: AppTheme.dim,
            ),
          ),
        ],
      ),
    );
  }
}

/// 与扫描页同款的小指标。
class _Metric extends StatelessWidget {
  const _Metric({required this.label, required this.value, this.color});

  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 10.5, color: AppTheme.dim),
          ),
          const SizedBox(height: 3),
          Text(
            value,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: color ?? AppTheme.text,
            ),
          ),
        ],
      ),
    );
  }
}
