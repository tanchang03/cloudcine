package com.cloudcine.tv.library

/**
 * 目录锚点：**新文件该归到哪部已有剧集**。
 *
 * ## 它解决什么问题
 *
 * 移植 PC 端 `lib/core/utils/directory_anchor.dart` 的判据。电视端原先只有
 * 「同一个文件 id 复用它自己的 `group_key`」这一层保护 —— 重扫**已有文件**
 * 不会分叉，但**新加进来的剧集**仍然按文件名 / 目录名重新算组：
 *
 * ```
 * /电影/指环王：力量之戒/S1(2022) 1080P/S01E05.mkv   ← 新文件
 * ```
 *
 * `S1(2022) 1080P` 不是容器目录（它带着年份，不能被当成季目录），于是
 * 解析器拿它当片名，算出一个**新的 `group_key`**，媒体库里就多出一部
 * 只有一集的《S1 2022 1080P》。
 *
 * 用户定的口径是：**在同一个剧集目录里发现的新媒体，统统归为该剧集。**
 * 文件名里的季集结构只说明「这是第几集」，不说明「这是哪部剧」。
 *
 * ## 判据（与 PC 端逐条同口径）
 *
 * 1. 只给**剧集**（`kind == "episode"`）用 —— 电影走不到这里，所以平铺目录
 *    （`/电影/` 里几十部片）不会被误吸。
 * 2. 从文件所在目录**由内到外**找，遇到第一个「有剧集文件」的目录就停下：
 *    * 里面恰好**一部**剧 ⇒ 锚定；
 *    * 里面有两部以上 ⇒ **不猜**（再往上看只会更笼统）；
 * 3. 根目录不当锚点。
 *
 * ⛔ 与 PC 端一样，**自己那一级也算**（`allowSelf`）：新集落在季目录里时，
 *    最贴近的证据正是「这个目录已经属于那部剧」。平铺目录的风险由第 1 条
 *    挡掉。
 */
data class DirAnchor(
    /** 目标作品的 `media_works.key`。 */
    val groupKey: String,
    /** 目标作品的标题；空串表示调用方保留解析出来的标题。 */
    val title: String,
)

object DirAnchors {

    /**
     * 找出 [dirPath] 该锚定的作品；定不下来返回 `null`。
     *
     * [anchorsByDir] 来自库（已有文件），[localByDir] 是本次扫描**已经处理过**
     * 的条目 —— 同一批里父目录先出队时，子目录里的新文件也能锚到刚入库的作品。
     * 两份合并后按 `groupKey` 去重：同一个作品在同一目录里有多个文件不算「多部」。
     *
     * @param dirPath 完整目录路径，带不带尾斜杠都吃。
     */
    fun anchorFor(
        dirPath: String,
        anchorsByDir: Map<String, List<DirAnchor>>,
        localByDir: Map<String, List<DirAnchor>> = emptyMap(),
    ): DirAnchor? {
        var dir = normalizeDirPath(dirPath)
        // 根目录不当锚点：它下面什么都可能有，把它当成「一部剧的目录」是
        // 最坏的一种猜测。与 PC 端 `DirectoryAnchorIndex._add` 跳过根同口径。
        while (dir != ROOT_PATH) {
            val merged = LinkedHashMap<String, DirAnchor>()
            anchorsByDir[dir]?.forEach { merged[it.groupKey] = it }
            localByDir[dir]?.forEach { merged[it.groupKey] = it }
            if (merged.isNotEmpty()) {
                // 闸：不唯一 → 不猜。⛔ 不继续往上找。
                return if (merged.size == 1) merged.values.first() else null
            }
            dir = parentDirPath(dir)
        }
        return null
    }
}
