package com.cloudcine.tv.library

/**
 * 一部作品在某个网盘目录下的**分支**（用户眼里的「一卷 / 一版」）。
 *
 * 移植 PC 端 `lib/domain/services/work_branch_index.dart`。现场：
 *
 * ```
 * /来自：分享/古·乐·风·华·录 (2026)/Season 1（DoVi)/
 * /来自：分享/古·乐·风·华·录 (2026)/Season 1（HDR.Vivid.60fps）/
 * ```
 *
 * 两个目录解析出同一个 `group_key`（`DirectoryTitle` 认季目录），合并成
 * 一部作品之后，剧集列表里 `S01E01…E19` 会**各出现两遍**。用户分不清哪一行
 * 是哪个版本，点播放也永远只会命中其中一条。
 *
 * 所以同一部剧、来自不同目录的条目要能**分开看**：这一层给出「有哪些分支、
 * 每一格叫什么」，简介页据此画一条「版」选择器。
 */
data class WorkBranch(
    /** 稳定键 = 分支目录路径（带尾斜杠）。 */
    val key: String,
    /** 显示名：目录末级名（`Season 1（DoVi)`）。 */
    val title: String,
    /** 目录名里声明的季号（`Season 1（DoVi)` → 1）。认不出为 `null`。 */
    val seasonNo: Int?,
    /** 这一分支里的文件落在哪些目录（自然序，带尾斜杠）。 */
    val dirs: List<String>,
    /** 全部条目，已按「季 → 部 → 集 → 名称」排序（与 `itemsForWork` 同口径）。 */
    val items: List<LibraryItem>,
) {
    override fun toString(): String = "WorkBranch(\"$title\", 季 $seasonNo, ${items.size} 项)"
}

/**
 * 「同一部剧」的分支推断 —— **纯函数，不碰数据库**。
 *
 * 判据与 PC 端逐条一致：
 *
 * * 按「父目录 + 剧名（[DirectoryTitle]）」分组；
 * * 组内再**按目录**拆成一条条分支；
 * * 同一组里两个目录声明了**同一个季号** ⇒ 「版本冲突」，简介页画「版」行；
 * * 第一季 / 第二季这种正常结构 ⇒ 有两条分支，但**不画**「版」行。
 *
 * ⛔ 按目录拆、不按季号拆：按季号拆会把两个 `S01` 目录合回一格，那正是要
 *    修的问题。一个目录里混着两季的结构极少见，裂开之后仍能分别看到。
 */
class WorkBranchIndex private constructor(
    private val byRoot: Map<String, List<WorkBranch>>,
    private val conflict: Set<String>,
) {

    fun branchesOf(workKey: String): List<WorkBranch> = byRoot[workKey] ?: emptyList()

    fun hasVersionConflict(workKey: String): Boolean = workKey in conflict

    val isEmpty: Boolean get() = byRoot.isEmpty()

    companion object {

        val empty: WorkBranchIndex = WorkBranchIndex(emptyMap(), emptySet())

        /**
         * 从媒体项推出分支表。
         *
         * @param workKeyOf 把「文件行上的 `group_key`」翻译成「它现在属于哪部
         *   作品」。电视端调 [LibraryDb.itemsForWork] 时已经拿到整部作品的
         *   并集，所以传一个常量即可；保留这个参数是为了与 PC 端同形，也方便
         *   以后处理别名行。
         */
        fun build(
            items: List<LibraryItem>,
            workKeyOf: (String) -> String?,
        ): WorkBranchIndex {
            if (items.isEmpty()) return empty

            // 1. 按「作品根 + 父目录 + 剧名」分组。
            val groups = LinkedHashMap<String, Group>()
            for (item in items) {
                val root = workKeyOf(item.groupKey)
                if (root.isNullOrEmpty()) continue
                val dir = normalizeDirPath(item.dirPath)
                val parent = parentDirPath(dir)
                val name = DirectoryTitle.seriesTitleOf(dir) ?: dir
                val id = "$root\u0000$parent\u0000$name"
                groups.getOrPut(id) { Group(root, parent, name) }.items.add(item)
            }

            // 2. 每组按目录拆分支；同一季出现在两个目录里 = 版本冲突。
            val byRoot = LinkedHashMap<String, MutableList<WorkBranch>>()
            val conflict = HashSet<String>()
            for (group in groups.values) {
                val parts = LinkedHashMap<String, MutableList<LibraryItem>>()
                for (item in group.items) {
                    parts.getOrPut(normalizeDirPath(item.dirPath)) { ArrayList() }.add(item)
                }
                val list = byRoot.getOrPut(group.root) { ArrayList() }
                val seenSeasons = HashSet<Int?>()
                var overlapped = false
                for ((dir, partItems) in parts) {
                    val seasonNo = DirectoryTitle.seasonOf(DirectoryTitle.dirNameOf(dir))
                    if (!seenSeasons.add(seasonNo)) overlapped = true
                    list.add(
                        WorkBranch(
                            key = dir,
                            title = DirectoryTitle.dirNameOf(dir).ifEmpty { group.series },
                            seasonNo = seasonNo,
                            dirs = listOf(dir),
                            items = partItems.sortedWith(ITEM_ORDER),
                        ),
                    )
                }
                if (overlapped) conflict.add(group.root)
            }
            for (list in byRoot.values) {
                list.sortBy { it.title }
            }
            return WorkBranchIndex(byRoot, conflict)
        }

        /**
         * 与 `LibraryDb.itemsForWork` 的排序**逐字一致**：
         * `(season IS NULL), season, (part IS NULL), part, (episode IS NULL), episode, name`。
         */
        private val ITEM_ORDER = Comparator<LibraryItem> { a, b ->
            var c = (a.season == null).compareTo(b.season == null)
            if (c != 0) return@Comparator c
            c = (a.season ?: 0).compareTo(b.season ?: 0)
            if (c != 0) return@Comparator c
            c = (a.part == null).compareTo(b.part == null)
            if (c != 0) return@Comparator c
            c = (a.part ?: 0).compareTo(b.part ?: 0)
            if (c != 0) return@Comparator c
            c = (a.episode == null).compareTo(b.episode == null)
            if (c != 0) return@Comparator c
            c = (a.episode ?: 0).compareTo(b.episode ?: 0)
            if (c != 0) return@Comparator c
            a.name.compareTo(b.name)
        }

        private class Group(
            val root: String,
            val parent: String,
            val series: String,
        ) {
            val items: MutableList<LibraryItem> = ArrayList()
        }
    }
}
