package com.cloudcine.tv

import android.content.Context

/**
 * 本 App 的**全局参数**（与登录态分开存）。
 *
 * ⛔ **不放进 `CredStore`**：那个类有 `clear()`（重新登录时整份清掉），
 *    把界面偏好混进去，一登出开关就跟着丢了 —— 而这是个「全局参数」，
 *    跟登不登录没关系。
 */
class AppPrefs(context: Context) {

    private val sp = context.applicationContext
        .getSharedPreferences("cloudcine_prefs", Context.MODE_PRIVATE)

    /**
     * 左上角那块调试浮层（帧率 / CPU / 内存 / 按键延迟）。
     *
     * **默认关**：它是给「对照实验」用的，平时看片挡着画面。
     * 要看的时候按 MENU → 调试 → 开启，**跨影片、跨重启都记得**。
     */
    var debugOverlay: Boolean
        get() = sp.getBoolean(KEY_DEBUG_OVERLAY, false)
        set(v) = sp.edit().putBoolean(KEY_DEBUG_OVERLAY, v).apply()

    /**
     * 全屏播放时右上角是否显示当前时间（`HH:mm`）。
     *
     * **默认开**：电视没有系统状态栏，播放页又是恒全屏 —— 想知道几点只能退出
     * 去看，而一小块时间的代价近乎为零。要关的时候 MENU → 显示时间 → 关闭，
     * **跨影片、跨重启都记得**。
     *
     * ⛔ 键名与 PC 端 `SettingKeys.showClock` 逐字一致（`show_clock`）。两端各
     *    写一套拼写的症状是「电脑上关了、电视上还开着」，而两边都不报错。
     */
    var showClock: Boolean
        get() = sp.getBoolean(KEY_SHOW_CLOCK, true)
        set(v) = sp.edit().putBoolean(KEY_SHOW_CLOCK, v).apply()

    /**
     * 多连接并行下载的**连接数**（`1` = 关掉并行，退回单连接）。
     *
     * 为什么默认 8：夸克对**单条连接**限速约 1 MiB/s（2026-10-06 实测：单连接
     * 稳态 1016~1022 KB/s、波动 <0.3%），而 4K 原画要 3.67 MiB/s ——
     * 单连接只有 27.8%，必然「播一会卡一会」。8 条连接实测 120 秒稳态
     * **8.03 MiB/s**（`8.03/8 = 1.004 MiB/s` 每连接，与单连接逐位吻合），
     * 对原画余量 2.19×。
     *
     * 保留 `1` 是为了能**现场做 A/B**：菜单里 1 ↔ 8 一换，「卡」与「不卡」
     * 是肉眼可见的差别 —— 这比任何日志都有说服力。
     */
    var parallelConnections: Int
        get() = sp.getInt(KEY_PARALLEL_CONNECTIONS, DEFAULT_PARALLEL_CONNECTIONS)
        set(v) = sp.edit().putInt(KEY_PARALLEL_CONNECTIONS, v).apply()

    /**
     * 播放器的**音效**（跟随片源 / 强制立体声）。见 [AudioEffect]。
     *
     * ⛔ 与「音轨」是两件不同的事：音轨是**片源里封着的流**（语言），
     *    而音效是**播放端对输出的处理方式**。别把两者合成一个菜单。
     *
     * ⛔ 存的是 [AudioEffect.id] 这个**字符串**，不是枚举序号 —— 以后在中间
     *    插一档，序号会错位，把用户的「强制立体声」静默变成别的档。
     *    （与 PC 端 `tables.dart` 的「枚举存名字不存序号」同一条约定。）
     *
     * ⛔ 这是**全局参数**：它描述的是「这台电视怎么接音箱」，与正在放哪部片
     *    无关 —— 换片、换集都不该把它重置掉。所以它不进逐文件的 `playback_prefs`。
     */
    var audioEffect: AudioEffect
        get() = AudioEffect.parse(sp.getString(KEY_AUDIO_EFFECT, null))
        set(v) = sp.edit().putString(KEY_AUDIO_EFFECT, v.id).apply()

    // ------------------------------------------------------------------
    // 在线升级
    // ------------------------------------------------------------------

    /**
     * 上次**成功**检查在线升级的时间（毫秒时间戳）。
     *
     * 用来做「启动时静默检查、24 小时内不重复」的节流。只记成功 ——
     * 断网时也记的话，用户一次断网启动就会让接下来一整天都不再检查。
     */
    var updateLastCheckAt: Long
        get() = sp.getLong(KEY_UPDATE_LAST_CHECK_AT, 0L)
        set(v) = sp.edit().putLong(KEY_UPDATE_LAST_CHECK_AT, v).apply()

    /**
     * 静默检查发现、但用户还没处理的新版本号（如 `0.1.20`）。
     *
     * 菜单里据此把「检查更新」显示成「检查更新（发现 x.y.z）」——
     * 静默检查**不弹窗**，但也不能让用户完全看不见。
     */
    var updatePendingVersion: String?
        get() = sp.getString(KEY_UPDATE_PENDING_VERSION, null)
        set(v) = sp.edit().putString(KEY_UPDATE_PENDING_VERSION, v).apply()

    /**
     * 用户点了「跳过此版本」的版本号。
     *
     * 只影响**静默检查**：手动进升级页时仍然会看到它 —— 否则「跳过」会变成
     * 「永远收不到」，而用户找不到撤销入口。
     */
    var updateSkippedVersion: String?
        get() = sp.getString(KEY_UPDATE_SKIPPED_VERSION, null)
        set(v) = sp.edit().putString(KEY_UPDATE_SKIPPED_VERSION, v).apply()

    companion object {
        /** 8 条是实测过的稳态点（见 [parallelConnections] 注释）。 */
        const val DEFAULT_PARALLEL_CONNECTIONS = 8

        /** 菜单里可选的档。 */
        val PARALLEL_CHOICES = intArrayOf(1, 2, 4, 8)

        private const val KEY_DEBUG_OVERLAY = "debug_overlay"
        private const val KEY_SHOW_CLOCK = "show_clock"
        private const val KEY_PARALLEL_CONNECTIONS = "parallel_connections"
        private const val KEY_AUDIO_EFFECT = "audio_effect"
        private const val KEY_UPDATE_LAST_CHECK_AT = "update_last_check_at"
        private const val KEY_UPDATE_PENDING_VERSION = "update_pending_version"
        private const val KEY_UPDATE_SKIPPED_VERSION = "update_skipped_version"
    }
}
