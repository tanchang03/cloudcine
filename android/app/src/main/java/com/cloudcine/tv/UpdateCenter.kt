package com.cloudcine.tv

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.content.FileProvider
import com.cloudcine.tv.library.UpdateAsset
import com.cloudcine.tv.library.UpdateInfo
import com.cloudcine.tv.library.UpdateVersions
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest

/**
 * 在线升级：拉清单 / 下载 APK / 拉起系统安装器。
 *
 * ## 新版本从哪来
 *
 * 以 **CI 构建产物**为准：`.github/workflows/release.yml` 在发布时生成
 * `latest.json` 并作为 Release 资产上传。本类只认一个稳定地址
 * （[MANIFEST_URL]），不调 GitHub API —— 省掉匿名额度，也不用从文件名猜平台。
 *
 * ## 为什么下载后还要校验签名
 *
 * CI 的 Android 包如果没配 `ANDROID_KEYSTORE_BASE64`，会退回 **debug 签名**，
 * 而每次构建的 debug 签名都不同。用户装上去只会看到系统一句「应用未安装」，
 * 完全不知道原因。这里在拉起安装器**之前**先比签名，把结论换成一句人话。
 *
 * ## 线程
 *
 * [fetch] / [download] 都是**阻塞**的，调用方必须放在 `Bg.run` 的后台线程里。
 * 本类不碰任何 View。
 */
class UpdateCenter(private val context: Context) {

    private val prefs = AppPrefs(context.applicationContext)

    fun currentVersion(): String = try {
        context.packageManager.getPackageInfo(context.packageName, 0).versionName ?: "0"
    } catch (_: Exception) {
        "0"
    }

    /** 拉取最新版本清单。失败抛 [IOException]（调用方决定怎么显示）。 */
    fun fetch(): UpdateInfo {
        val conn = (URL(MANIFEST_URL).openConnection() as HttpURLConnection).apply {
            connectTimeout = 15_000
            readTimeout = 20_000
            instanceFollowRedirects = true
            setRequestProperty("Accept", "application/json")
            setRequestProperty("User-Agent", "CloudCine-Android/${currentVersion()}")
        }
        try {
            val code = conn.responseCode
            if (code != HttpURLConnection.HTTP_OK) {
                throw IOException("更新服务器返回 HTTP $code")
            }
            val body = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            return UpdateInfo.fromJson(body)
        } finally {
            conn.disconnect()
        }
    }

    /**
     * 启动时的静默检查。**24 小时内只查一次**，失败直接抛给调用方（由它记日志）。
     *
     * 发现新版时写进 [AppPrefs.updatePendingVersion]，菜单据此显示提示；
     * 用户跳过过的版本不再提示。
     */
    fun checkSilently(): UpdateInfo? {
        val now = System.currentTimeMillis()
        if (now - prefs.updateLastCheckAt < CHECK_INTERVAL_MS) return null

        val info = fetch()
        prefs.updateLastCheckAt = now

        val current = currentVersion()
        if (!UpdateVersions.isNewer(info.version, current)) {
            prefs.updatePendingVersion = null
            return null
        }
        if (info.version == prefs.updateSkippedVersion) return null
        prefs.updatePendingVersion = info.version
        return info
    }

    /** 手动检查成功后也记一下时间，避免紧接着的静默检查重复发请求。 */
    fun markChecked() {
        prefs.updateLastCheckAt = System.currentTimeMillis()
    }

    /** 下载 APK 到 `cacheDir/updates/`，边下边回调 `(已下载, 总长)`。 */
    fun download(asset: UpdateAsset, onProgress: (Long, Long) -> Unit): File {
        // ⛔ 清单来自网络，文件名不能直接拼进路径：`../../x` 会写到缓存目录之外。
        val fileName = File(asset.name).name
        if (fileName.isEmpty() || fileName != asset.name) {
            throw IOException("安装包文件名不合法")
        }
        if (URL(asset.url).protocol != "https") {
            throw IOException("安装包地址不是 https，拒绝下载")
        }

        val dir = File(context.cacheDir, "updates").apply { mkdirs() }
        val target = File(dir, fileName)
        if (target.exists()) target.delete()

        val conn = (URL(asset.url).openConnection() as HttpURLConnection).apply {
            connectTimeout = 15_000
            readTimeout = 60_000
            instanceFollowRedirects = true
            setRequestProperty("User-Agent", "CloudCine-Android/${currentVersion()}")
        }
        // ⛔ 用 `getHeaderField` 而不是 `contentLengthLong`：后者要 API 24，
        //    而本工程 minSdk 是 21，lint 的 NewApi 会直接让构建失败。
        val total = conn.getHeaderField("Content-Length")?.toLongOrNull() ?: -1L
        try {
            val code = conn.responseCode
            if (code != HttpURLConnection.HTTP_OK) {
                throw IOException("下载失败：HTTP $code")
            }
            conn.inputStream.use { input ->
                FileOutputStream(target).use { out ->
                    val buf = ByteArray(64 * 1024)
                    var done = 0L
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        out.write(buf, 0, n)
                        done += n
                        onProgress(done, total)
                    }
                }
            }
        } catch (t: Throwable) {
            target.delete()
            throw t
        } finally {
            conn.disconnect()
        }

        if (asset.size > 0 && target.length() != asset.size) {
            val actual = target.length()
            target.delete()
            throw IOException("下载不完整：应为 ${asset.size} 字节，实际 $actual 字节")
        }
        if (asset.sha256.isNotEmpty()) {
            val actual = sha256(target)
            if (!actual.equals(asset.sha256, ignoreCase = true)) {
                target.delete()
                throw IOException("安装包校验失败（sha256 不匹配），已删除")
            }
        } else {
            Log.w(TAG, "清单没有给 sha256，跳过校验：${asset.name}")
        }
        return target
    }

    /**
     * 拉起系统安装器。
     *
     * ⛔ 先比签名再拉起：debug 签名的 CI 包与正式包不能覆盖安装，系统只会给
     *    一句「应用未安装」。这里提前说清楚「签名不一致，先卸载旧版」。
     */
    fun install(file: File) {
        verifySignature(file)
        val uri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            file,
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
    }

    /**
     * 能不能拉起系统安装器。
     *
     * ⛔ **不能只看 `canRequestPackageInstalls()`**：小米电视把「安装未知来源
     *    的应用」做成了**全局**开关（存在 `Settings.Secure.install_non_market_apps`），
     *    标准 API 在开关打开时仍然返回 false（2026-12 真机实测，Android 9 /
     *    MiTV-MFTP0）。旧代码据此在下载前直接 return，用户看到的就是
     *    「点了下载没反应」。
     *
     * ⛔ 这里也不能直接返回 true 糊过去：标准 AOSP 设备上确实需要用户授权，
     *    真正的拦截交给系统安装器，但至少我们要能识别出「已经允许」的电视。
     */
    fun canInstallPackages(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return true
        if (context.packageManager.canRequestPackageInstalls()) return true
        return globalUnknownSourcesAllowed()
    }

    /** 小米电视的全局开关：`1` = 允许安装未知来源应用。 */
    private fun globalUnknownSourcesAllowed(): Boolean = try {
        Settings.Secure.getInt(
            context.contentResolver,
            "install_non_market_apps",
            0,
        ) == 1
    } catch (e: Exception) {
        Log.w(TAG, "读取 install_non_market_apps 失败", e)
        false
    }

    /**
     * 打开「允许安装未知应用」设置页，返回是否成功拉起。
     *
     * ⛔ 小米电视对 `ACTION_MANAGE_UNKNOWN_APP_SOURCES`、`APPLICATION_DETAILS_SETTINGS`
     *    都不响应（resolve 直接 No activity found），必须兜底到它自己的
     *    `com.xiaomi.mitv.settings/.entry.SecurityActivity`。每一步都先 resolve
     *    再 start，失败继续试下一个，绝不静默吞掉。
     */
    fun openInstallPermissionSettings(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        val pkgUri = Uri.parse("package:${context.packageName}")
        val candidates = listOf(
            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, pkgUri),
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, pkgUri),
            Intent().setComponent(
                ComponentName(
                    "com.xiaomi.mitv.settings",
                    "com.xiaomi.mitv.settings.entry.SecurityActivity",
                ),
            ),
            Intent(Settings.ACTION_SECURITY_SETTINGS),
            Intent(Settings.ACTION_SETTINGS),
            Intent().setComponent(
                ComponentName(
                    "com.xiaomi.mitv.settings",
                    "com.xiaomi.mitv.settings.entry.MainActivity",
                ),
            ),
        )
        for (intent in candidates) {
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (intent.component == null &&
                intent.resolveActivity(context.packageManager) == null
            ) {
                continue
            }
            try {
                context.startActivity(intent)
                Log.i(TAG, "已打开安装权限设置页：${intent.component ?: intent.action}")
                return true
            } catch (e: Exception) {
                Log.w(TAG, "打不开设置页 ${intent.component ?: intent.action}", e)
            }
        }
        Log.w(TAG, "所有「安装未知应用」设置页都打不开")
        return false
    }

    // ------------------------------------------------------------------
    // 签名
    // ------------------------------------------------------------------

    @Suppress("DEPRECATION")
    private fun verifySignature(apk: File) {
        val pm = context.packageManager
        val current = signaturesOf(
            pm.getPackageInfo(context.packageName, PackageManager.GET_SIGNATURES),
        )
        val target = signaturesOf(
            pm.getPackageArchiveInfo(apk.absolutePath, PackageManager.GET_SIGNATURES),
        )
        if (target.isEmpty()) {
            throw IOException("不是有效的 APK，读不到签名")
        }
        if (current.isNotEmpty() && current.intersect(target).isEmpty()) {
            throw IOException(
                "安装包签名与当前应用不一致（CI 可能用了 debug 签名）。" +
                    "请先在系统里卸载旧版，再安装这个包。",
            )
        }
    }

    @Suppress("DEPRECATION")
    private fun signaturesOf(info: PackageInfo?): Set<String> {
        val sigs = info?.signatures ?: return emptySet()
        return sigs.map { sha256(it.toByteArray()) }.toSet()
    }

    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes)
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }

    private fun sha256(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    companion object {
        private const val TAG = "CloudCine"

        /**
         * 更新清单地址：Release 页的 `latest` 别名。
         *
         * 每次发版 CI 会把 `latest.json` 作为资产上传（见 release.yml 的
         * release job），所以这个地址永远指向最新一版，客户端不用知道 tag。
         */
        const val MANIFEST_URL =
            "https://github.com/tanchang03/cloudcine/releases/latest/download/latest.json"

        /** 静默检查的节流窗口：24 小时。 */
        private const val CHECK_INTERVAL_MS = 24L * 60 * 60 * 1000
    }
}
