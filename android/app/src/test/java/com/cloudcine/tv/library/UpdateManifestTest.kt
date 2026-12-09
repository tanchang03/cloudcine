package com.cloudcine.tv.library

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 在线升级清单的解析与版本比较。
 *
 * 用 `MiniJson` 而不是 `org.json`：JVM 单测跑在 `android.jar` 的空壳实现上，
 * `org.json` 的方法体全被抹掉 —— 用它的解析器在这里根本跑不起来。
 */
class UpdateManifestTest {

    private fun manifest(): String = """
        {
          "schema": 1,
          "version": "0.1.20",
          "tag": "v0.1.20",
          "releaseUrl": "https://github.com/tanchang03/cloudcine/releases/tag/v0.1.20",
          "notes": "## 更新内容\n- 修了一个问题",
          "assets": [
            {"platform":"macos","name":"cloudcine-0.1.20-macos.dmg","url":"https://e/x.dmg","sha256":"AA","size":10},
            {"platform":"windows","name":"cloudcine-0.1.20-windows-x64.msi","url":"https://e/x.msi","size":20},
            {"platform":"android","name":"cloudcine-0.1.20-b120-android.apk","url":"https://e/x.apk","size":30}
          ]
        }
    """.trimIndent()

    @Test
    fun `完整清单全部字段都读出来`() {
        val info = UpdateInfo.fromJson(manifest())
        assertEquals("0.1.20", info.version)
        assertEquals("v0.1.20", info.tag)
        assertEquals(3, info.assets.size)
        assertTrue(info.notes.contains("修了一个问题"))
        assertTrue(info.releaseUrl.contains("/releases/tag/v0.1.20"))
    }

    @Test
    fun `sha256 统一转小写`() {
        val info = UpdateInfo.fromJson(manifest())
        assertEquals("aa", info.assetFor("macos")!!.sha256)
    }

    @Test
    fun `Android 选中 apk`() {
        val info = UpdateInfo.fromJson(manifest())
        assertEquals("apk", info.assetFor("android")!!.extension)
    }

    @Test
    fun `没有该平台时返回 null`() {
        val info = UpdateInfo.fromJson(manifest())
        assertNull(info.assetFor("linux"))
    }

    @Test
    fun `缺 version 直接抛`() {
        val bad = manifest().replace("\"version\": \"0.1.20\",", "")
        try {
            UpdateInfo.fromJson(bad)
            throw AssertionError("应当抛 IllegalArgumentException")
        } catch (e: IllegalArgumentException) {
            assertTrue(e.message!!.contains("version"))
        }
    }

    @Test
    fun `没有资产直接抛`() {
        val bad = manifest().substringBefore("\"assets\"") + "\"assets\": [] }"
        try {
            UpdateInfo.fromJson(bad)
            throw AssertionError("应当抛 IllegalArgumentException")
        } catch (e: IllegalArgumentException) {
            assertTrue(e.message!!.contains("交付物"))
        }
    }

    @Test
    fun `坏掉的资产项被跳过，好的仍然保留`() {
        val text = manifest().replace(
            "{\"platform\":\"android\"",
            "{\"platform\":\"android\",\"name\":\"\",\"url\":\"\"},{\"platform\":\"android\"",
        )
        val info = UpdateInfo.fromJson(text)
        assertEquals(3, info.assets.size)
    }

    @Test
    fun `版本比较：0_1_10 比 0_1_9 新`() {
        assertTrue(UpdateVersions.isNewer("0.1.10", "0.1.9"))
        assertTrue(UpdateVersions.compare("0.1.10", "0.1.9") > 0)
        // 字符串比较会得出反的结论 —— 这条是「别用字符串比大小」的证据。
        assertTrue("0.1.10" < "0.1.9")
    }

    @Test
    fun `版本比较：段数不同时短的补 0`() {
        assertEquals(0, UpdateVersions.compare("0.2", "0.2.0"))
        assertTrue(UpdateVersions.isNewer("1.0.1", "1.0"))
    }

    @Test
    fun `版本比较：剥掉 v 前缀与 build 后缀`() {
        assertEquals(0, UpdateVersions.compare("v0.1.19+119", "0.1.19"))
    }
}
