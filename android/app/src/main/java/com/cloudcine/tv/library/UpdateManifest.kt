package com.cloudcine.tv.library

/**
 * 在线升级的**清单解析与版本比较**（纯逻辑，可在 JVM 单测里跑）。
 *
 * ## 为什么单独一个文件
 *
 * 升级要读 CI 生成的 `latest.json`。解析逻辑必须能被单测覆盖 —— 而本工程的
 * JVM 单测跑在 `android.jar` 的空壳实现上，`org.json` 的方法体全被抹掉。
 * 所以这里用 [MiniJson]（零依赖、可单测），与备份清单同一套理由。
 *
 * 版本比较同样只写一遍：`0.1.10` 与 `0.1.9` 按字符串比会得出反的结论，
 * 而那个错误**不会报错**，只会让用户永远收不到升级提示。
 */
data class UpdateAsset(
    val platform: String,
    val name: String,
    val url: String,
    val sha256: String = "",
    val size: Long = 0,
) {
    /** 小写扩展名：`apk` / `dmg` / `zip` / `msi`。 */
    val extension: String
        get() = name.substringAfterLast('.', "").lowercase()
}

data class UpdateInfo(
    val version: String,
    val tag: String,
    val notes: String,
    val releaseUrl: String,
    val assets: List<UpdateAsset>,
) {
    /**
     * 某个平台的首选交付物。
     *
     * 按 [PREFERRED_KINDS] 的顺序找；都找不到时退回该平台的第一个资产 ——
     * 清单将来多一种包型时，旧客户端也不会「有更新但下不了」。
     */
    fun assetFor(platform: String): UpdateAsset? {
        for (kind in PREFERRED_KINDS[platform].orEmpty()) {
            assets.firstOrNull { it.platform == platform && it.extension == kind }?.let { return it }
        }
        return assets.firstOrNull { it.platform == platform }
    }

    companion object {
        /** 各平台优先选的包型。Android 只有一个通用 APK。 */
        val PREFERRED_KINDS: Map<String, List<String>> = mapOf(
            "macos" to listOf("dmg", "zip"),
            "windows" to listOf("msi", "zip"),
            "android" to listOf("apk"),
        )

        /**
         * 解析 `latest.json`。
         *
         * 只强制要求 `version` 与非空 `assets`；其余字段缺失退默认值。
         * 清单是 CI 生成的，但用户可能从反代 / 缓存拿到一份旧版本 ——
         * 「少一个字段」应该降级显示，而不是让升级入口整个报错。
         */
        fun fromJson(text: String): UpdateInfo {
            val root = MiniJson.parseObject(text)
            val version = (root["version"] as? String)?.trim().orEmpty()
            require(version.isNotEmpty()) { "更新清单缺少 version" }

            val rawAssets = root["assets"] as? List<*>
            val assets = rawAssets.orEmpty().mapNotNull { item ->
                val m = item as? Map<*, *> ?: return@mapNotNull null
                val platform = (m["platform"] as? String)?.trim().orEmpty()
                val name = (m["name"] as? String)?.trim().orEmpty()
                val url = (m["url"] as? String)?.trim().orEmpty()
                if (platform.isEmpty() || name.isEmpty() || url.isEmpty()) return@mapNotNull null
                UpdateAsset(
                    platform = platform,
                    name = name,
                    url = url,
                    sha256 = (m["sha256"] as? String)?.trim()?.lowercase().orEmpty(),
                    size = asLong(m["size"]) ?: 0,
                )
            }
            require(assets.isNotEmpty()) { "更新清单里没有任何可下载的交付物" }

            val tag = (root["tag"] as? String)?.trim().orEmpty()
            return UpdateInfo(
                version = version,
                tag = tag.ifEmpty { "v$version" },
                notes = (root["notes"] as? String).orEmpty(),
                releaseUrl = (root["releaseUrl"] as? String).orEmpty(),
                assets = assets,
            )
        }

        private fun asLong(v: Any?): Long? = when (v) {
            is Long -> v
            is Int -> v.toLong()
            is Double -> v.toLong()
            is String -> v.toLongOrNull()
            else -> null
        }
    }
}

/** 版本号比较（`x.y.z`，容忍 `v` 前缀、`+build` 与 `-pre` 后缀）。 */
object UpdateVersions {

    fun parts(raw: String): List<Int> {
        var s = raw.trim()
        if (s.startsWith("v") || s.startsWith("V")) s = s.substring(1)
        val cut = s.indexOfFirst { it == '+' || it == '-' }
        if (cut >= 0) s = s.substring(0, cut)
        if (s.isEmpty()) return listOf(0)
        return s.split('.').map { it.trim().toIntOrNull() ?: 0 }
    }

    /** `a > b` 返回正数，`a < b` 返回负数，相等返回 0。短的一边补 0。 */
    fun compare(a: String, b: String): Int {
        val pa = parts(a)
        val pb = parts(b)
        val n = maxOf(pa.size, pb.size)
        for (i in 0 until n) {
            val x = pa.getOrElse(i) { 0 }
            val y = pb.getOrElse(i) { 0 }
            if (x != y) return x.compareTo(y)
        }
        return 0
    }

    fun isNewer(candidate: String, current: String): Boolean = compare(candidate, current) > 0
}
