package com.example.my_ecosystem

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import kotlin.math.max

/**
 * Injects input when a paired device controls this phone: touches, swipes,
 * system buttons and text. (Android only allows this through an
 * Accessibility service the user turns on once.)
 */
class InputService : AccessibilityService() {
    private val main = Handler(Looper.getMainLooper())

    // --- live touch, streamed as continued gesture strokes (Android 8+) ---
    private var stroke: GestureDescription.StrokeDescription? = null
    private var inFlight = false
    private var lastX = 0f
    private var lastY = 0f
    private var lastT = 0L
    private val pending = ArrayList<FloatArray>() // points waiting for the previous segment
    private var pendingUp = false
    private var fallback: Path? = null // recorded path when continuation isn't supported
    private var fallbackStart = 0L
    private var continuationBroken = false

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        EcosystemPlugin.emit(mapOf("event" to "host", "accessibility" to true))
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        instance = null
        EcosystemPlugin.emit(mapOf("event" to "host", "accessibility" to false))
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() {}

    fun touch(action: String, x: Float, y: Float) = main.post {
        when (action) {
            "down" -> down(x, y)
            "move" -> move(x, y)
            "up" -> up(x, y)
        }
    }

    fun cancelTouch() = main.post {
        if (stroke != null || fallback != null) up(lastX, lastY)
    }

    private fun down(x: Float, y: Float) {
        pending.clear()
        pendingUp = false
        lastX = x; lastY = y
        lastT = SystemClock.uptimeMillis()
        fallback = Path().apply { moveTo(x, y) }
        fallbackStart = lastT
        if (Build.VERSION.SDK_INT < 26 || continuationBroken) return
        val p = Path().apply { moveTo(x, y); lineTo(x + 0.5f, y + 0.5f) }
        val s = GestureDescription.StrokeDescription(p, 0, 1, true)
        stroke = s
        dispatch(s)
    }

    private fun move(x: Float, y: Float) {
        fallback?.lineTo(x, y)
        if (stroke == null) return
        pending.add(floatArrayOf(x, y))
        if (!inFlight) flush()
    }

    private fun up(x: Float, y: Float) {
        val rec = fallback
        fallback = null
        if (stroke == null) {
            // no live stroke: replay the recorded gesture now (taps, swipes, long-presses)
            if (rec != null) {
                rec.lineTo(x + 0.5f, y + 0.5f)
                val dur = max(1L, SystemClock.uptimeMillis() - fallbackStart).coerceAtMost(59_000L)
                dispatchGesture(
                    GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(rec, 0, dur)).build(),
                    null, null,
                )
            }
            return
        }
        pending.add(floatArrayOf(x, y))
        pendingUp = true
        if (!inFlight) flush()
    }

    private fun flush() {
        if (Build.VERSION.SDK_INT < 26) return
        val s = stroke ?: return
        if (pending.isEmpty() && !pendingUp) return
        val path = Path().apply { moveTo(lastX, lastY) }
        for (pt in pending) path.lineTo(pt[0], pt[1])
        if (pending.isEmpty()) path.lineTo(lastX + 0.5f, lastY + 0.5f)
        val last = pending.lastOrNull()
        if (last != null) {
            lastX = last[0]; lastY = last[1]
        }
        pending.clear()
        val now = SystemClock.uptimeMillis()
        val dur = (now - lastT).coerceIn(8, 100)
        lastT = now
        val end = pendingUp
        val next = s.continueStroke(path, 0, dur, !end)
        stroke = if (end) null else next
        if (end) pendingUp = false
        dispatch(next)
    }

    private fun dispatch(s: GestureDescription.StrokeDescription) {
        inFlight = true
        val ok = dispatchGesture(GestureDescription.Builder().addStroke(s).build(), object : GestureResultCallback() {
            override fun onCompleted(gestureDescription: GestureDescription?) {
                inFlight = false
                flush()
            }

            override fun onCancelled(gestureDescription: GestureDescription?) {
                inFlight = false
                if (stroke != null) {
                    // this device can't continue strokes: record and replay instead
                    continuationBroken = true
                    stroke = null
                    pending.clear()
                    if (pendingUp) {
                        pendingUp = false
                        fallback = null
                    }
                }
            }
        }, main)
        if (!ok) inFlight = false
    }

    // --- scrolling: wheel notches become swipes (coalesced per 60 ms) ---
    private var scrollV = 0f
    private var scrollH = 0f
    private var scrollX = 0f
    private var scrollY = 0f
    private var scrollQueued = false

    fun scroll(v: Float, h: Float, x: Float, y: Float) = main.post {
        scrollV += v
        scrollH += h
        scrollX = x
        scrollY = y
        if (!scrollQueued) {
            scrollQueued = true
            main.postDelayed({ doScroll() }, 60)
        }
    }

    private fun doScroll() {
        scrollQueued = false
        val density = resources.displayMetrics.density
        val step = 90f * density
        val dy = (scrollV * step).coerceIn(-1600f, 1600f)
        val dx = (-scrollH * step).coerceIn(-1600f, 1600f)
        scrollV = 0f
        scrollH = 0f
        if (dx == 0f && dy == 0f) return
        val m = resources.displayMetrics
        val sx = scrollX.coerceIn(4f, m.widthPixels - 4f)
        val sy = scrollY.coerceIn(4f, m.heightPixels - 4f)
        val ex = (sx + dx).coerceIn(2f, m.widthPixels - 2f)
        val ey = (sy + dy).coerceIn(2f, m.heightPixels - 2f)
        val p = Path().apply { moveTo(sx, sy); lineTo(ex, ey) }
        dispatchGesture(GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(p, 0, 120)).build(), null, null)
    }

    // --- system buttons ---
    fun global(name: String) = main.post {
        val a = when (name) {
            "back" -> GLOBAL_ACTION_BACK
            "home" -> GLOBAL_ACTION_HOME
            "recents" -> GLOBAL_ACTION_RECENTS
            "notifications" -> GLOBAL_ACTION_NOTIFICATIONS
            "quicksettings" -> GLOBAL_ACTION_QUICK_SETTINGS
            "power" -> GLOBAL_ACTION_POWER_DIALOG
            "lock" -> if (Build.VERSION.SDK_INT >= 28) GLOBAL_ACTION_LOCK_SCREEN else return@post
            "screenshot" -> if (Build.VERSION.SDK_INT >= 28) GLOBAL_ACTION_TAKE_SCREENSHOT else return@post
            else -> return@post
        }
        performGlobalAction(a)
    }

    // --- text ---
    private fun focused(): AccessibilityNodeInfo? {
        val n = rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return null
        return if (n.isEditable) n else null
    }

    private fun current(n: AccessibilityNodeInfo): String {
        if (Build.VERSION.SDK_INT >= 26 && n.isShowingHintText) return ""
        return n.text?.toString() ?: ""
    }

    private fun setText(n: AccessibilityNodeInfo, text: String, cursor: Int) {
        n.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        })
        select(n, cursor, cursor)
    }

    private fun select(n: AccessibilityNodeInfo, start: Int, end: Int) {
        n.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, start)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, end)
        })
    }

    private fun sel(n: AccessibilityNodeInfo, len: Int): Pair<Int, Int> {
        var s = n.textSelectionStart
        var e = n.textSelectionEnd
        if (s < 0 || e < 0) { s = len; e = len }
        return Pair(minOf(s, e).coerceIn(0, len), maxOf(s, e).coerceIn(0, len))
    }

    fun typeText(t: String) = main.post {
        val n = focused() ?: return@post
        val text = current(n)
        val (s, e) = sel(n, text.length)
        setText(n, text.substring(0, s) + t + text.substring(e), s + t.length)
    }

    fun key(combo: String) = main.post {
        val k = combo.removePrefix("shift+")
        when (k) {
            "esc" -> { performGlobalAction(GLOBAL_ACTION_BACK); return@post }
            "home" -> if (focused() == null) { performGlobalAction(GLOBAL_ACTION_HOME); return@post }
        }
        val n = focused() ?: return@post
        val text = current(n)
        val (s, e) = sel(n, text.length)
        when (k) {
            "backspace" -> if (s != e) setText(n, text.removeRange(s, e), s)
                else if (s > 0) setText(n, text.removeRange(s - 1, s), s - 1)
            "delete" -> if (s != e) setText(n, text.removeRange(s, e), s)
                else if (s < text.length) setText(n, text.removeRange(s, s + 1), s)
            "enter", "numenter" -> {
                if (Build.VERSION.SDK_INT >= 30 &&
                    n.actionList.any { it.id == AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id }) {
                    n.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
                } else if (n.isMultiLine) {
                    setText(n, text.substring(0, s) + "\n" + text.substring(e), s + 1)
                }
            }
            "tab" -> setText(n, text.substring(0, s) + "\t" + text.substring(e), s + 1)
            "left" -> select(n, (s - 1).coerceAtLeast(0), (s - 1).coerceAtLeast(0))
            "right" -> select(n, (e + 1).coerceAtMost(text.length), (e + 1).coerceAtMost(text.length))
            "home", "up" -> select(n, 0, 0)
            "end", "down" -> select(n, text.length, text.length)
            "ctrl+a" -> select(n, 0, text.length)
            "ctrl+c" -> n.performAction(AccessibilityNodeInfo.ACTION_COPY)
            "ctrl+x" -> n.performAction(AccessibilityNodeInfo.ACTION_CUT)
            "ctrl+v" -> n.performAction(AccessibilityNodeInfo.ACTION_PASTE)
        }
    }

    companion object {
        @Volatile
        var instance: InputService? = null
    }
}
