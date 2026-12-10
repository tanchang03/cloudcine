import 'package:flutter/material.dart';

import '../../core/utils/format.dart';
import '../../domain/entities/media_item.dart';
import '../theme/app_theme.dart';

/// 用户在「清理播放进度」对话框里做的选择。
class ClearPlaybackProgressResult {
  const ClearPlaybackProgressResult({
    required this.itemIds,
    required this.clearPlayed,
  });

  /// 勾选要清理的条目（`MediaItem.id`）。
  final Set<String> itemIds;

  /// 是否连「已看」标记一起清。
  ///
  /// `false` = 只清进度条（续播点 + 历史最大位置），保留已读回执。
  final bool clearPlayed;
}

/// 「清理播放进度」对话框 —— 勾选要清理的剧集。
///
/// ## 为什么需要它
///
/// 用户想**二次追剧**时，最碍事的是每集底下那条进度条：点开一集又从上一次
/// 的位置接着播，而不是从头开始。而「清理」必须是**可选范围**的：只想重看
/// 第 1 季的人，不该被迫把第 2 季的进度也清掉。
///
/// ## 默认勾选哪些
///
/// 默认勾上**有播放记录**的条目（历史进度 / 续播点 / 已读回执任一存在）。
/// 这样「打开 → 确认」就是「把这部剧的进度全部清掉」——最常见的用法；
/// 想只清某几集时，取消掉不想动的即可。
///
/// ## 两个开关的语义
///
///   * 「同时清除已看标记」默认**开启**。这是「二次追剧」的完整语义：
///     清理后点播放会从第一集重新开始，而不是回到上次看过的那一集；
///   * 关掉它 = 只清进度条，保留「已看」。适合「不想让追剧 NEW 重新出现，
///     但想把每集的进度条归零」的场景。
///
/// ⚠️ 开启时如果这些集是在**追剧开始之后**才入库的，它们会重新显示 NEW。
///    这是「回到未看过」的必然结果，对话框正文里如实写出来。
class ClearPlaybackProgressDialog extends StatefulWidget {
  const ClearPlaybackProgressDialog({
    super.key,
    required this.items,
    required this.maxPositions,
    required this.resumePositions,
    this.workTitle,
  });

  /// 可清理的条目。调用方传**已按季 / 集排序**的列表。
  final List<MediaItem> items;

  /// 每条的历史最大位置（详情页进度条读的那一份）。
  final Map<String, Duration> maxPositions;

  /// 每条的续播点。
  final Map<String, Duration> resumePositions;

  /// 作品标题，用于拼 `剧名 S01E03` 这种行标题。
  final String? workTitle;

  /// 弹出对话框。返回 `null` = 取消。
  static Future<ClearPlaybackProgressResult?> show(
    BuildContext context, {
    required List<MediaItem> items,
    required Map<String, Duration> maxPositions,
    required Map<String, Duration> resumePositions,
    String? workTitle,
  }) {
    return showDialog<ClearPlaybackProgressResult>(
      context: context,
      // 这是「改数据」的操作，点外面关掉太容易误触。
      barrierDismissible: false,
      builder:
          (_) => ClearPlaybackProgressDialog(
            items: items,
            maxPositions: maxPositions,
            resumePositions: resumePositions,
            workTitle: workTitle,
          ),
    );
  }

  @override
  State<ClearPlaybackProgressDialog> createState() =>
      _ClearPlaybackProgressDialogState();
}

class _ClearPlaybackProgressDialogState
    extends State<ClearPlaybackProgressDialog> {
  late final Set<String> _selected;
  bool _clearPlayed = true;

  @override
  void initState() {
    super.initState();
    // 默认勾上有播放记录的条目（见类文档）。
    _selected = {
      for (final item in widget.items)
        if (_hasProgress(item)) item.id,
    };
  }

  bool _hasProgress(MediaItem item) =>
      widget.maxPositions.containsKey(item.id) ||
      widget.resumePositions.containsKey(item.id) ||
      item.lastPlayedAt != null;

  bool get _allSelected =>
      widget.items.isNotEmpty &&
      widget.items.every((item) => _selected.contains(item.id));

  void _toggle(MediaItem item) {
    setState(() {
      if (!_selected.remove(item.id)) _selected.add(item.id);
    });
  }

  void _selectAll() {
    setState(() {
      _selected
        ..clear()
        ..addAll(widget.items.map((item) => item.id));
    });
  }

  void _clearSelection() {
    setState(_selected.clear);
  }

  /// 这一条现在的播放状态（给用户判断「清它有没有意义」）。
  String _statusOf(MediaItem item) {
    final max = widget.maxPositions[item.id];
    final resume = widget.resumePositions[item.id];
    final totalMs = item.durationMs;
    if (max != null && totalMs != null && totalMs > 0) {
      final percent =
          (max.inMilliseconds / totalMs * 100).clamp(0, 100).round();
      return '已看 $percent%';
    }
    if (resume != null) return '续播 ${formatDuration(resume)}';
    if (max != null) return '看到 ${formatDuration(max)}';
    if (item.lastPlayedAt != null) return '已看过';
    return '无进度';
  }

  @override
  Widget build(BuildContext context) {
    final count = _selected.length;
    return Dialog(
      backgroundColor: AppTheme.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: AppTheme.line, width: 0.5),
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 40, vertical: 32),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(),
            const Divider(height: 1),
            _body(),
            const Divider(height: 1),
            _footer(count),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 14, 10, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(top: 2),
            child: Icon(
              Icons.cleaning_services_rounded,
              size: 18,
              color: AppTheme.warn,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '清理播放进度',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.text,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  '勾选要清理的剧集。清理后进度条会归零，'
                  '${_clearPlayed ? "点播放从片头重新开始" : "但保留「已看」标记"}。',
                  style: const TextStyle(
                    fontSize: 11.5,
                    height: 1.65,
                    color: AppTheme.muted,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(),
            iconSize: 17,
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      ),
    );
  }

  Widget _body() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '已选 ${_selected.length} / 共 ${widget.items.length} 集',
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.text,
                ),
              ),
              const Spacer(),
              TextButton(
                onPressed: _allSelected ? null : _selectAll,
                child: Text(
                  _allSelected ? '已全选' : '全选 ${widget.items.length} 集',
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
              TextButton(
                onPressed: _selected.isEmpty ? null : _clearSelection,
                child: const Text('取消选择', style: TextStyle(fontSize: 12.5)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 380),
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: widget.items.length,
              itemBuilder: (context, index) {
                final item = widget.items[index];
                return _row(item);
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _row(MediaItem item) {
    final selected = _selected.contains(item.id);
    final hasProgress = _hasProgress(item);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color:
            selected
                ? Color.alphaBlend(
                  AppTheme.accent.withValues(alpha: 0.14),
                  AppTheme.panel2,
                )
                : AppTheme.panel2,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          onTap: () => _toggle(item),
          borderRadius: BorderRadius.circular(8),
          hoverColor: AppTheme.panel3,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            child: Row(
              children: [
                Icon(
                  selected
                      ? Icons.check_box_rounded
                      : Icons.check_box_outline_blank,
                  size: 18,
                  color: selected ? AppTheme.accent : AppTheme.dim,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    item.rowLabel(
                      RowLabelStyle.withTitle,
                      workTitle: widget.workTitle,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                      color: hasProgress ? AppTheme.text : AppTheme.muted,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  _statusOf(item),
                  style: TextStyle(
                    fontSize: 11,
                    color: hasProgress ? AppTheme.accent : AppTheme.dim,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _footer(int count) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _clearPlayedToggle(),
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed:
                    count == 0
                        ? null
                        : () => Navigator.of(context).pop(
                          ClearPlaybackProgressResult(
                            itemIds: _selected.toSet(),
                            clearPlayed: _clearPlayed,
                          ),
                        ),
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.danger,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 11,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(9),
                  ),
                ),
                icon: const Icon(Icons.delete_sweep_rounded, size: 17),
                label: Text(
                  count == 0 ? '没有选中剧集' : '清理 $count 集进度',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _clearPlayedToggle() {
    return Material(
      color: AppTheme.panel2,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: () => setState(() => _clearPlayed = !_clearPlayed),
        borderRadius: BorderRadius.circular(8),
        hoverColor: AppTheme.panel3,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  _clearPlayed
                      ? Icons.check_box_rounded
                      : Icons.check_box_outline_blank,
                  size: 18,
                  color: _clearPlayed ? AppTheme.accent : AppTheme.dim,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '同时清除「已看」标记',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: AppTheme.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _clearPlayed
                          ? '这些集会回到未看过：点播放从第一集开始。'
                              '追剧开始后才入库的集会重新显示 NEW。'
                          : '只清空进度条，保留「已看」标记（NEW 不会重新出现）。',
                      style: const TextStyle(
                        fontSize: 11,
                        height: 1.5,
                        color: AppTheme.muted,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
