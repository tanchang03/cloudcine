package com.cloudcine.tv.library

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * [DirAnchors] 的判据 —— 移植 PC 端 `directory_anchor_test.dart` 的
 * 「允许自己那一级」那一组。
 *
 * ## 为什么必须钉死
 *
 * 锚点判错是**静默分叉**：新集要么被吸进平铺目录里某部不相干的剧，要么
 * 按目录名另起一部只有一集的「作品」。用户只会看到「媒体库里多了一格」，
 * 很难联想到是扫描时的一次猜测。
 */
class DirAnchorsTest {

    private fun anchor(key: String, title: String = key) = DirAnchor(key, title)

    @Test
    fun `自己那一级恰好一部剧就锚定`() {
        val hit = DirAnchors.anchorFor(
            "/电影/指环王/S1(2022) 1080P/",
            mapOf("/电影/指环王/S1(2022) 1080P/" to listOf(anchor("指环王"))),
        )
        assertEquals("指环王", hit?.groupKey)
    }

    @Test
    fun `自己那一级有两部剧就不猜`() {
        assertNull(
            DirAnchors.anchorFor(
                "/电影/混放/",
                mapOf("/电影/混放/" to listOf(anchor("甲"), anchor("乙"))),
            ),
        )
    }

    @Test
    fun `自己那一级没有就往上找`() {
        val hit = DirAnchors.anchorFor(
            "/剧/兰香如故/去头去尾版/",
            mapOf("/剧/兰香如故/" to listOf(anchor("兰香如故", "兰香如故"))),
        )
        assertEquals("兰香如故", hit?.groupKey)
    }

    @Test
    fun `往上第一级有两部剧也不猜`() {
        assertNull(
            DirAnchors.anchorFor(
                "/电影/混放/新目录/",
                mapOf("/电影/混放/" to listOf(anchor("甲"), anchor("乙"))),
            ),
        )
    }

    @Test
    fun `本批已处理过的条目也能当锚点`() {
        val hit = DirAnchors.anchorFor(
            "/剧/新剧/S01/",
            emptyMap(),
            mapOf("/剧/新剧/S01/" to listOf(anchor("新剧"))),
        )
        assertEquals("新剧", hit?.groupKey)
    }

    @Test
    fun `库与本批合并后按作品键去重`() {
        val hit = DirAnchors.anchorFor(
            "/剧/新剧/",
            mapOf("/剧/新剧/" to listOf(anchor("新剧"))),
            mapOf("/剧/新剧/" to listOf(anchor("新剧"))),
        )
        assertEquals("新剧", hit?.groupKey)
    }

    @Test
    fun `根目录不当锚点`() {
        assertNull(
            DirAnchors.anchorFor(
                "/",
                mapOf("/" to listOf(anchor("某部剧"))),
            ),
        )
    }

    @Test
    fun `路径带不带尾斜杠都能找到`() {
        val hit = DirAnchors.anchorFor(
            "/剧/新剧/S01",
            mapOf("/剧/新剧/S01/" to listOf(anchor("新剧"))),
        )
        assertEquals("新剧", hit?.groupKey)
    }
}
