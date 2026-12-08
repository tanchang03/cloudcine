package com.cloudcine.tv.library

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [DirectoryTitle] 的季目录 / 季号判据 —— 与 PC 端
 * `test/domain/directory_title_season_test.dart` 同口径。
 *
 * ## 为什么这几条必须钉死
 *
 * `Season 1（DoVi)` 与 `Season 1（HDR.Vivid.60fps）` 如果**不被认成容器**，
 * 解析器就会拿目录名当片名，同一部剧的两个版本各成一部作品；如果**认过头**
 * （把 `指环王…S1(2022) 1080P` 这种「剧名 + 季标记」也当容器），作品名会
 * 退化成上一级的 `电影`。两种错都不会报错，只会在媒体库里多一格 / 少一格。
 */
class DirectoryTitleSeasonTest {

    @Test
    fun `带画质后缀的季目录是容器`() {
        assertTrue(DirectoryTitle.isContainerSegment("Season 1（DoVi)"))
        assertTrue(DirectoryTitle.isContainerSegment("Season 1（HDR.Vivid.60fps）"))
        assertTrue(DirectoryTitle.isContainerSegment("S01 1080P"))
        assertTrue(DirectoryTitle.isContainerSegment("第1季 4K"))
        assertTrue(DirectoryTitle.isContainerSegment("Season 1  1080P"))
    }

    @Test
    fun `剧名里带季标记的目录不是容器`() {
        // 它是作品名，不是季目录：末级就是它，不能再往上取到「电影」。
        assertFalse(DirectoryTitle.isContainerSegment("指环王：力量之戒 S1(2022) 1080P"))
        assertFalse(DirectoryTitle.isContainerSegment("S01 师父领进门"))
    }

    @Test
    fun `季目录的季号`() {
        assertEquals(1, DirectoryTitle.seasonOf("Season 1（DoVi)"))
        assertEquals(1, DirectoryTitle.seasonOf("Season 1（HDR.Vivid.60fps）"))
        assertEquals(2, DirectoryTitle.seasonOf("S02"))
        assertEquals(3, DirectoryTitle.seasonOf("第三季"))
        assertEquals(10, DirectoryTitle.seasonOf("第十季"))
    }

    @Test
    fun `剧名里的季标记不算季号`() {
        assertNull(DirectoryTitle.seasonOf("指环王：力量之戒 S1(2022) 1080P"))
    }

    @Test
    fun `路径末级目录名`() {
        assertEquals("Season 1（DoVi)", DirectoryTitle.dirNameOf("/x/古乐/Season 1（DoVi)/"))
        assertEquals("古乐", DirectoryTitle.dirNameOf("/x/古乐"))
        assertEquals("", DirectoryTitle.dirNameOf("/"))
    }
}
