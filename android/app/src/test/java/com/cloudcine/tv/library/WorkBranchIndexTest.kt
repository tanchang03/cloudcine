package com.cloudcine.tv.library

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [WorkBranchIndex] 的判据 —— 与 PC 端 `work_branch_index_test.dart` 同口径。
 *
 * ## 为什么必须钉死
 *
 * 「版」选择器画错不会报错：
 *   * 两个版本目录被合成一格 ⇒ 列表里 `S01E01…E19` 各出现两遍，用户分不清
 *     哪一行是哪个版本（这就是 2026-12-08 的现场）；
 *   * 普通的「第一季 / 第二季」被误判成「版本」⇒ 多出一行没用的胶囊，把列表
 *     往下挤，而且选中一版会只剩一季 —— 用户会以为另一季丢了。
 */
class WorkBranchIndexTest {

    private fun item(
        dirPath: String,
        season: Int?,
        episode: Int?,
        name: String = "e$episode.mkv",
        groupKey: String = "古乐风华录",
        part: Int? = null,
    ) = LibraryItem(
        id = "$dirPath#$name",
        provider = "quark",
        fileId = "fid-$dirPath-$name",
        dirId = "dir",
        name = name,
        dirPath = dirPath,
        groupKey = groupKey,
        kind = "episode",
        title = "古·乐·风·华·录 2026",
        year = 2026,
        season = season,
        episode = episode,
        episodeEnd = null,
        part = part,
        partLabel = null,
        container = "mkv",
        resolution = null,
        sizeBytes = null,
        durationMs = null,
        resumePositionMs = null,
        maxPositionMs = null,
        lastPlayedAt = null,
        thumbUrl = null,
        faceAnchorX = null,
        videoWidth = null,
        videoHeight = null,
        isSampleOrExtra = false,
    )

    private fun build(items: List<LibraryItem>) =
        WorkBranchIndex.build(items) { "古乐风华录" }

    @Test
    fun `两个同季版本目录 → 两条分支且冲突`() {
        val dovi = "/来自：分享/古·乐·风·华·录 (2026)/Season 1（DoVi)/"
        val hdr = "/来自：分享/古·乐·风·华·录 (2026)/Season 1（HDR.Vivid.60fps）/"
        val index = build(
            listOf(
                item(dovi, 1, 1),
                item(dovi, 1, 2),
                item(hdr, 1, 1),
                item(hdr, 1, 2),
            ),
        )
        val branches = index.branchesOf("古乐风华录")
        assertEquals(2, branches.size)
        assertTrue(index.hasVersionConflict("古乐风华录"))
        assertEquals("Season 1（DoVi)", branches[0].title)
        assertEquals("Season 1（HDR.Vivid.60fps）", branches[1].title)
        assertEquals(1, branches[0].seasonNo)
        assertEquals(2, branches[0].items.size)
    }

    @Test
    fun `第一季第二季 → 两条分支但不冲突`() {
        val index = build(
            listOf(
                item("/剧/古乐/第一季/", 1, 1),
                item("/剧/古乐/第二季/", 2, 1),
            ),
        )
        assertEquals(2, index.branchesOf("古乐风华录").size)
        assertFalse(index.hasVersionConflict("古乐风华录"))
    }

    @Test
    fun `跨父目录的同季目录不算版本冲突`() {
        val index = build(
            listOf(
                item("/来自：分享/古乐/Season 1/", 1, 1),
                item("/电影/古乐（重制）/Season 1/", 1, 1),
            ),
        )
        assertFalse(index.hasVersionConflict("古乐风华录"))
    }

    @Test
    fun `合并进来的别名行按作品根归到同一组`() {
        val index = build(
            listOf(
                item("/剧/古乐/Season 1/", 1, 1, groupKey = "古乐风华录"),
                item("/剧/古乐/Season 1/", 1, 2, groupKey = "season1dovi"),
            ),
        )
        val branches = index.branchesOf("古乐风华录")
        assertEquals(1, branches.size)
        assertEquals(2, branches[0].items.size)
    }

    @Test
    fun `分支里的条目按季集排序`() {
        val dir = "/剧/古乐/Season 1/"
        val index = build(
            listOf(
                item(dir, 1, 3, name = "c.mkv"),
                item(dir, 1, 1, name = "a.mkv"),
                item(dir, 1, 2, name = "b.mkv"),
            ),
        )
        assertEquals(
            listOf(1, 2, 3),
            index.branchesOf("古乐风华录").single().items.map { it.episode },
        )
    }

    @Test
    fun `没有条目时为空`() {
        val index = build(emptyList())
        assertTrue(index.isEmpty)
        assertTrue(index.branchesOf("古乐风华录").isEmpty())
        assertFalse(index.hasVersionConflict("古乐风华录"))
    }
}
