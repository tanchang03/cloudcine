package com.cloudcine.tv

import android.content.Context
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView

/**
 * 安装引导弹窗 —— 原生自绘，视觉与 [ConfirmDialogView] 同一套。
 *
 * 为什么不用一条状态行：电视上的安装权限（尤其小米）藏在**三层菜单**里，
 * 一句话说不清「去哪、点哪个、回来怎么办」，用户只会看到「点了没反应」。
 * 这里把步骤逐条写出来，并给一个能直接跳过去的按钮；跳不过去时正文会换成
 * 手动路径，而不是继续假装已经打开了设置。
 *
 * 交互与 [ConfirmDialogView] 一致：`←→` 在「稍后 / 去设置」之间移动，
 * `OK` 执行，`返回` = 稍后；除方向/OK/返回外的按键一律吞掉，避免漏到
 * 下面的更新页触发别的动作。
 */
class InstallGuideDialogView(context: Context) : FrameLayout(context) {

    var onPrimary: (() -> Unit)? = null
    var onSecondary: (() -> Unit)? = null

    private lateinit var titleView: TextView
    private lateinit var bodyView: TextView
    private val buttons = ArrayList<TextView>()

    private var selected = 1

    init {
        setBackgroundColor(0xB3000000.toInt())
        isClickable = true
        visibility = View.GONE

        val card = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = cardBackground()
            setPadding(dp(44f).toInt(), dp(30f).toInt(), dp(44f).toInt(), dp(26f).toInt())
        }

        titleView = TextView(context).apply {
            text = "需要允许安装更新"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 21f)
            gravity = Gravity.START
        }
        card.addView(titleView)

        bodyView = TextView(context).apply {
            setTextColor(MUTED)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14.5f)
            setLineSpacing(dp(6f), 1f)
            setPadding(0, dp(14f).toInt(), 0, 0)
        }
        card.addView(
            bodyView,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )

        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.END
            setPadding(0, dp(24f).toInt(), 0, 0)
        }
        row.addView(makeButton(0, "稍后"))
        row.addView(makeButton(1, "去设置"))
        card.addView(
            row,
            LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT,
            ),
        )

        addView(
            card,
            LayoutParams(dp(640f).toInt(), ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER),
        )
    }

    // ------------------------------------------------------------------

    fun show(body: String, primaryLabel: String = "去设置") {
        bodyView.text = body
        buttons.getOrNull(0)?.text = "稍后"
        buttons.getOrNull(1)?.text = primaryLabel
        selected = 1
        applySelection()
        visibility = View.VISIBLE
    }

    fun setBody(body: String) {
        bodyView.text = body
    }

    fun setPrimaryLabel(label: String) {
        buttons.getOrNull(1)?.text = label
        applySelection()
    }

    fun dismiss() {
        visibility = View.GONE
    }

    val isShowing: Boolean get() = visibility == View.VISIBLE

    /** 返回 true 表示按键被弹窗吃掉。 */
    fun onKey(keyCode: Int): Boolean {
        when (keyCode) {
            KeyEvent.KEYCODE_DPAD_LEFT -> { move(-1); return true }
            KeyEvent.KEYCODE_DPAD_RIGHT -> { move(1); return true }
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> {
                activate(); return true
            }
            KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_MENU, KeyEvent.KEYCODE_ESCAPE -> {
                dismiss()
                onSecondary?.invoke()
                return true
            }
            else -> return true
        }
    }

    private fun move(delta: Int) {
        val next = (selected + delta).coerceIn(0, buttons.size - 1)
        if (next == selected) return
        selected = next
        applySelection()
    }

    private fun activate() {
        if (selected == 0) {
            dismiss()
            onSecondary?.invoke()
        } else {
            dismiss()
            onPrimary?.invoke()
        }
    }

    private fun applySelection() {
        for ((i, tv) in buttons.withIndex()) {
            tv.background = chipBackground(i == selected, primary = i == 1)
            tv.setTextColor(if (i == selected) Color.WHITE else MUTED)
        }
    }

    private fun makeButton(index: Int, label: String): TextView {
        val tv = TextView(context).apply {
            text = label
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15.5f)
            gravity = Gravity.CENTER
            setPadding(dp(30f).toInt(), 0, dp(30f).toInt(), 0)
            background = chipBackground(index == selected, primary = index == 1)
            setTextColor(if (index == selected) Color.WHITE else MUTED)
            isClickable = true
            setOnClickListener {
                selected = index
                applySelection()
                activate()
            }
        }
        tv.layoutParams = LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            dp(42f).toInt(),
        ).apply { if (index > 0) marginStart = dp(14f).toInt() }
        buttons.add(tv)
        return tv
    }

    private fun cardBackground() = GradientDrawable().apply {
        orientation = GradientDrawable.Orientation.TOP_BOTTOM
        colors = intArrayOf(CARD_TOP, CARD_BOTTOM)
        cornerRadius = dp(22f)
        setStroke(dp(0.8f).toInt().coerceAtLeast(1), 0x24FFFFFF)
    }

    private fun chipBackground(selected: Boolean, primary: Boolean) = GradientDrawable().apply {
        cornerRadius = dp(8f)
        setColor(
            when {
                selected && primary -> ACCENT
                selected -> 0x33FFFFFF
                else -> 0x14FFFFFF
            }
        )
    }

    private fun dp(v: Float): Float = v * resources.displayMetrics.density

    private companion object {
        const val CARD_TOP = 0xFA262E42.toInt()
        const val CARD_BOTTOM = 0xF5141824.toInt()
        const val ACCENT = 0xFF7F77DD.toInt()
        const val MUTED = 0xFFD3D1C7.toInt()
    }
}
