package com.cloudcine.tv

import android.app.Activity
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.ScrollView
import android.widget.TextView
import com.cloudcine.tv.library.UpdateAsset
import com.cloudcine.tv.library.UpdateInfo
import com.cloudcine.tv.library.UpdateVersions
import com.cloudcine.tv.pan.Bg
import java.io.File

/**
 * **检查更新** —— 电视上唯一能触发升级的入口。
 *
 * ## 为什么要有独立一页，而不是塞进「刮削设置」
 *
 * 升级是「整个应用」的事，与刮削凭证没有关系。而且它需要一个**能长时间
 * 显示状态**的地方：下载 APK 要几十秒，进度、失败原因、签名不一致的提示
 * 都得有地方落。塞进设置页的话，用户一按返回就什么都看不到了。
 *
 * ## 操作路径
 *
 * 进页面**自动检查一次**（用户点进来就是想知道有没有新版）。发现新版后，
 * 同一个按钮变成「下载并安装 x.y.z」：下载完成 → 拉起系统安装器。
 * Android 8.0+ 如果没允许「安装未知应用」，会先跳到那个设置页。
 *
 * ⛔ 与其它页面一致：`isFocusable` 的普通 View 在电视上靠框架触发点击不可靠，
 *    OK 在 [dispatchKeyEvent] 里自管。
 */
class UpdateActivity : Activity() {

    private lateinit var center: UpdateCenter

    private lateinit var status: TextView
    private lateinit var notes: TextView
    private lateinit var action: TextView
    private lateinit var skip: TextView
    private lateinit var progress: ProgressBar
    private lateinit var versionLine: TextView
    private lateinit var guide: InstallGuideDialogView

    private var info: UpdateInfo? = null
    private var asset: UpdateAsset? = null
    private var busy = false

    /** 已下载好的 APK。重试安装时复用它，不重新下一遍。 */
    private var downloaded: File? = null

    /** 刚从系统设置页回来：允许后自动续上安装，不用用户再猜点哪。 */
    private var awaitingPermission = false
    private var awaitingSince = 0L

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        center = UpdateCenter(this)

        val scroll = ScrollView(this).apply {
            setBackgroundColor(BG)
            isVerticalScrollBarEnabled = false
        }
        scroll.addView(buildContent(), FrameLayout.LayoutParams(MATCH, WRAP))

        val root = FrameLayout(this).apply { setBackgroundColor(BG) }
        root.addView(scroll, FrameLayout.LayoutParams(MATCH, MATCH))

        guide = InstallGuideDialogView(this).apply {
            onPrimary = { onGuidePrimary() }
            onSecondary = { onGuideSecondary() }
        }
        root.addView(guide, FrameLayout.LayoutParams(MATCH, MATCH))
        setContentView(root)

        // 进页面就查一次：用户点「检查更新」进来，就是想现在知道结果。
        check()
    }

    override fun onResume() {
        super.onResume()
        if (!awaitingPermission) return
        awaitingPermission = false
        val file = downloaded ?: return
        // 只认最近这一次「去设置」：用户从设置页绕去别处很久再回来时，
        // 不该突然弹出安装器。
        if (System.currentTimeMillis() - awaitingSince > PERMISSION_RETURN_WINDOW_MS) {
            status.setTextColor(DIM)
            status.text = "已返回。安装包还在，需要继续安装时点下面的按钮。"
            setAction(continueLabel())
            return
        }
        if (center.canInstallPackages()) {
            // 用户已经打开开关：直接续上刚才的安装，不再让他点第二次。
            startInstall(file)
        } else {
            status.setTextColor(WARN_YELLOW)
            status.text = "已从设置返回，但还没检测到开关打开。打开「安装未知来源的应用」后，点下面的「继续安装」。"
            setAction(continueLabel())
        }
    }

    // ------------------------------------------------------------------

    private fun buildContent(): View {
        val column = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(48), dp(24), dp(48), dp(24))
        }

        val head = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        head.addView(
            ImageView(this).apply { setImageResource(R.mipmap.ic_launcher) },
            LinearLayout.LayoutParams(dp(30), dp(30)),
        )
        head.addView(
            TextView(this).apply {
                text = "检查更新"
                setTextColor(Color.WHITE)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
                setPadding(dp(12), 0, 0, 0)
            },
        )
        column.addView(head)

        column.addView(
            TextView(this).apply {
                text = "新版本以 CI 构建产物为准。下载完成后由系统安装器覆盖安装，" +
                    "媒体库索引、登录态与播放记录都会保留。"
                setTextColor(FAINT)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
                setPadding(0, dp(8), 0, dp(6))
            },
        )

        versionLine = TextView(this).apply {
            text = "当前版本：${center.currentVersion()}"
            setTextColor(DIM)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setPadding(0, dp(4), 0, dp(14))
        }
        column.addView(versionLine)

        status = TextView(this).apply {
            setTextColor(DIM)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setPadding(0, dp(4), 0, dp(10))
            text = "正在检查更新…"
        }
        column.addView(status)

        progress = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            visibility = View.GONE
        }
        column.addView(
            progress,
            LinearLayout.LayoutParams(MATCH, dp(6)).apply { topMargin = dp(4) },
        )

        action = TextView(this).apply {
            text = "检查更新"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            gravity = Gravity.CENTER
            setPadding(dp(28), dp(12), dp(28), dp(12))
            isFocusable = true
            isFocusableInTouchMode = true
            setOnClickListener { onAction() }
            setOnFocusChangeListener { _, hasFocus -> paintAction(hasFocus) }
        }
        paintAction(false)
        column.addView(
            action,
            LinearLayout.LayoutParams(dp(260), WRAP).apply { topMargin = dp(14) },
        )

        // 「跳过此版本」：只影响静默检查，用户之后手动进来仍能看到它。
        // 默认 GONE —— 没发现新版时这一行不该占位。
        skip = TextView(this).apply {
            text = "跳过此版本"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            gravity = Gravity.CENTER
            setPadding(dp(18), dp(8), dp(18), dp(8))
            isFocusable = true
            isFocusableInTouchMode = true
            visibility = View.GONE
            setOnClickListener { skipVersion() }
            setOnFocusChangeListener { v, hasFocus ->
                val t = v as TextView
                t.background = GradientDrawable().apply {
                    cornerRadius = dp(16).toFloat()
                    setColor(if (hasFocus) 0x1FFFFFFF else 0x0DFFFFFF)
                }
                t.setTextColor(if (hasFocus) Color.WHITE else DIM)
            }
        }
        column.addView(
            skip,
            LinearLayout.LayoutParams(dp(260), WRAP).apply { topMargin = dp(8) },
        )

        notes = TextView(this).apply {
            setTextColor(FAINT)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(0, dp(18), 0, 0)
            text = ""
            maxLines = 14
            ellipsize = TextUtils.TruncateAt.END
        }
        column.addView(notes)

        column.addView(
            TextView(this).apply {
                text = "OK 执行 · 返回 退出"
                setTextColor(FAINT)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
                setPadding(0, dp(22), 0, 0)
            },
        )
        return column
    }

    private fun paintAction(focused: Boolean) {
        action.background = GradientDrawable().apply {
            cornerRadius = dp(20).toFloat()
            setColor(if (focused) BRAND_SOLID else 0x14FFFFFF)
        }
        action.setTextColor(if (focused) 0xFF1A1533.toInt() else 0xFFB9C0CC.toInt())
    }

    private fun setAction(label: String, enabled: Boolean = true) {
        action.text = label
        action.isEnabled = enabled
        action.alpha = if (enabled) 1f else 0.5f
        action.requestFocus()
    }

    // ------------------------------------------------------------------
    // 检查 / 下载 / 安装
    // ------------------------------------------------------------------

    private fun onAction() {
        if (busy) return
        if (info != null && asset != null) {
            install()
        } else {
            check()
        }
    }

    private fun check() {
        if (busy) return
        busy = true
        info = null
        asset = null
        downloaded = null
        awaitingPermission = false
        guide.dismiss()
        skip.visibility = View.GONE
        progress.visibility = View.GONE
        notes.text = ""
        status.setTextColor(DIM)
        status.text = "正在检查更新…（最多 20 秒）"
        setAction("检查中…", enabled = false)

        Bg.run({ center.fetch() }) { latest, err ->
            busy = false
            if (err != null || latest == null) {
                status.setTextColor(BAD_RED)
                status.text = "检查失败：${err?.message ?: "未知错误"}"
                setAction("重试")
                Log.w(TAG, "检查更新失败", err)
                return@run
            }

            center.markChecked()
            val current = center.currentVersion()
            versionLine.text = "当前版本：$current"

            if (!UpdateVersions.isNewer(latest.version, current)) {
                status.setTextColor(OK_GREEN)
                status.text = "已是最新版本（$current）。"
                setAction("再检查一次")
                return@run
            }

            val a = latest.assetFor("android")
            if (a == null) {
                status.setTextColor(BAD_RED)
                status.text = "发现 ${latest.version}，但这个版本没有 Android 安装包。"
                setAction("再检查一次")
                return@run
            }

            info = latest
            asset = a
            status.setTextColor(BRAND_TINT)
            status.text = "发现新版本 ${latest.version}（当前 $current）"
            notes.text = latest.notes.trim()
            skip.visibility = View.VISIBLE
            setAction("下载并安装 ${latest.version}")
            Log.i(TAG, "发现新版本 ${latest.version}：${a.name}")
        }
    }

    private fun install() {
        val a = asset ?: return

        // 已经下好了（例如上次拉起安装器后用户又回来）：直接复用，别重下。
        val cached = downloaded
        if (cached != null && cached.exists()) {
            startInstall(cached)
            return
        }

        skip.visibility = View.GONE
        busy = true
        progress.visibility = View.VISIBLE
        progress.progress = 0
        status.setTextColor(DIM)
        status.text = "正在下载 ${a.name}…"
        setAction("下载中…", enabled = false)

        Bg.run({
            center.download(a) { done, total ->
                runOnUiThread {
                    if (total > 0) {
                        progress.progress = ((done * 100) / total).toInt().coerceIn(0, 100)
                        status.text = "正在下载 ${a.name}… ${progress.progress}%"
                    } else {
                        status.text = "正在下载 ${a.name}… ${done / 1024 / 1024} MB"
                    }
                }
            }
        }) { file, err ->
            busy = false
            if (err != null || file == null) {
                progress.visibility = View.GONE
                status.setTextColor(BAD_RED)
                status.text = "下载失败：${err?.message ?: "未知错误"}"
                setAction("重试下载")
                Log.w(TAG, "下载更新包失败", err)
                return@run
            }

            progress.progress = 100
            downloaded = file
            startInstall(file)
        }
    }

    // ------------------------------------------------------------------
    // 安装权限引导
    // ------------------------------------------------------------------

    /**
     * 安装包已就绪，准备拉起系统安装器。
     *
     * ⛔ 权限检查放在**下载之后**：点按钮先看到进度，而不是被一个用户看不懂的
     *    提示挡住。安装包留在缓存里，授权后直接复用。
     */
    private fun startInstall(file: File) {
        if (!center.canInstallPackages()) {
            showPermissionGuide()
            return
        }
        openInstaller(file)
    }

    private fun showPermissionGuide(openFailed: Boolean = false) {
        guide.setPrimaryLabel(if (openFailed) "我已开启" else "去设置")
        guide.show(
            if (openFailed) MANUAL_STEPS else GUIDE_STEPS,
            primaryLabel = if (openFailed) "我已开启" else "去设置",
        )
        status.setTextColor(WARN_YELLOW)
        status.text = "安装包已下载好。按弹窗提示允许「云影」安装应用后会自动继续。"
        setAction(continueLabel())
    }

    private fun onGuidePrimary() {
        if (!center.openInstallPermissionSettings()) {
            // 打不开设置页就把手动路径摆在正文里，别让用户以为已经跳过去了。
            showPermissionGuide(openFailed = true)
            return
        }
        awaitingPermission = true
        awaitingSince = System.currentTimeMillis()
        status.setTextColor(DIM)
        status.text = "已打开「账号与安全」。打开「安装未知来源的应用」后按返回键，会自动继续安装。"
    }

    private fun onGuideSecondary() {
        status.setTextColor(DIM)
        status.text = "安装包已下载好，随时可以继续安装。"
        setAction(continueLabel())
    }

    private fun continueLabel(): String =
        info?.version?.let { "继续安装 $it" } ?: "继续安装"

    /**
     * 跳过当前发现的版本。
     *
     * 只写 `update_skipped_version`，**不**写「以后不再检查」—— 用户手动
     * 进来时仍然能看到这个版本，否则「跳过」会变成「永远收不到」。
     */
    private fun skipVersion() {
        val v = info?.version ?: return
        val prefs = AppPrefs(this)
        prefs.updateSkippedVersion = v
        prefs.updatePendingVersion = null
        Log.i(TAG, "已跳过版本 $v")
        finish()
    }

    /** 把已下载的 APK 交给系统安装器，并把结果写回状态行。 */
    private fun openInstaller(file: File) {
        status.setTextColor(DIM)
        status.text = "下载完成，正在打开系统安装器…"
        setAction("重新安装", enabled = true)
        try {
            center.install(file)
            status.text = "已打开系统安装器。按提示完成安装后重新打开应用即可。"
        } catch (e: Exception) {
            status.setTextColor(BAD_RED)
            status.text = "无法安装：${e.message}"
            Log.w(TAG, "拉起安装器失败", e)
        }
    }

    // ------------------------------------------------------------------

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        // 引导弹窗开着时，方向键/OK 全部交给它，绝不能漏到下面的按钮上。
        if (guide.isShowing) {
            if (event.action == KeyEvent.ACTION_DOWN) guide.onKey(event.keyCode)
            return true
        }
        if (isCenter(event.keyCode) && (action.hasFocus() || skip.hasFocus())) {
            // ⛔ DOWN 与 UP 都要吞：只吞 DOWN 的话，焦点系统还会用 UP 再点一次。
            if (event.action == KeyEvent.ACTION_DOWN) {
                if (action.hasFocus()) action.performClick() else skip.performClick()
            }
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    private fun isCenter(keyCode: Int): Boolean =
        keyCode == KeyEvent.KEYCODE_DPAD_CENTER ||
            keyCode == KeyEvent.KEYCODE_ENTER ||
            keyCode == KeyEvent.KEYCODE_NUMPAD_ENTER

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()

    companion object {
        private const val TAG = "CloudCine"
        private const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT
        private const val WRAP = ViewGroup.LayoutParams.WRAP_CONTENT

        private const val BG = 0xFF101216.toInt()
        private const val DIM = 0xFF9AA3B2.toInt()
        private const val FAINT = 0xFF6B7280.toInt()
        private const val BRAND_TINT = 0xFFA9A3F5.toInt()
        private const val BRAND_SOLID = 0xFF7F77DD.toInt()
        private const val OK_GREEN = 0xFF5FD08A.toInt()
        private const val BAD_RED = 0xFFFF8A8A.toInt()
        private const val WARN_YELLOW = 0xFFFFC46B.toInt()

        /** 从「去设置」到返回的合理窗口：超过就视为放弃，不再自动拉起安装器。 */
        private const val PERMISSION_RETURN_WINDOW_MS = 10L * 60 * 1000

        /**
         * 电视上的安装权限藏在系统设置里，小米电视尤其绕。
         * 必须把「在哪、点哪个、回来怎么办」一次说清，否则用户只会看到
         * 「点了没反应」。
         */
        private const val GUIDE_STEPS =
            "安装包已下载好，只差最后一步：\n\n" +
                "1. 点「去设置」，打开「账号与安全」\n" +
                "2. 打开「安装未知来源的应用」\n" +
                "3. 按返回键回到云影，会自动继续安装\n\n" +
                "如果没找到开关：电视首页 → 设置 → 账号与安全"

        private const val MANUAL_STEPS =
            "没找到可自动打开的设置页，请手动操作：\n\n" +
                "1. 按遥控器「主页」键回到电视首页\n" +
                "2. 进入 设置 → 账号与安全\n" +
                "3. 打开「安装未知来源的应用」\n" +
                "4. 重新打开云影 → 检查更新 → 继续安装\n\n" +
                "安装包已下载好，不需要重新下载。"
    }
}
