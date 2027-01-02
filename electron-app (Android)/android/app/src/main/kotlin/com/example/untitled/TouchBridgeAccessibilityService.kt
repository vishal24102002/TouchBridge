// PLACE AT: android/app/src/main/kotlin/<your/package/path>/TouchBridgeAccessibilityService.kt
// Same package line requirement as the other two native files — they must
// all match your actual applicationId.

package com.example.untitled

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.DisplayMetrics
import android.util.Log
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.inputmethod.EditorInfo

/// Executes the same wire-protocol commands ClientPage.js/network_service.dart
/// send everywhere else (mouse_move_abs:fx,fy, mouse_click, key:text,
/// shortcut:name, ...) using Android's AccessibilityService APIs — the
/// only way to inject input system-wide without root.
///
/// Important platform differences from a real desktop, documented rather
/// than silently papered over:
///   - Android has no persistent mouse cursor. This maintains a virtual
///     cursor position in memory — set directly from mouse_move_abs's
///     fractional (0.0-1.0) coordinates, the preferred/current command,
///     with legacy relative mouse_move:dx,dy still supported for older
///     clients — and dispatches taps/drags at that position. An optional
///     on-screen dot (needs "draw over other apps" permission) shows
///     where it currently is — purely for a local person watching the
///     phone; it's not required for commands to work.
///   - mouse_right_click has no Android equivalent, so it's mapped to a
///     long-press (the closest analogous gesture).
///   - key:<text> finds the currently-focused editable field and APPENDS
///     to its existing text via ACTION_SET_TEXT. This ignores wherever
///     the on-screen text cursor visually is (AccessibilityService can't
///     reliably read/set cursor position across arbitrary third-party
///     apps) — it always appends at the end. backspace removes the last
///     character the same way.
///   - Most desktop shortcuts (arrow keys, ctrl+c, F-keys, ...) have no
///     Android equivalent at all and are intentionally no-ops here (see
///     handleShortcut) — only the ones with a real system action
///     (back/home/recents/screenshot) are wired up.
class TouchBridgeAccessibilityService : AccessibilityService() {

    companion object {
        private const val TAG = "TouchBridgeInput"

        // Sole running instance, set on connect/cleared on disconnect —
        // this is how MainActivity's MethodChannel handler (running in a
        // totally separate object) reaches whichever service instance the
        // system currently has bound. Standard pattern for singleton
        // system services like this.
        @Volatile
        var instance: TouchBridgeAccessibilityService? = null
            private set

        fun isRunning(): Boolean = instance != null
    }

    private val mainHandler = Handler(Looper.getMainLooper())

    private var screenWidth = 0
    private var screenHeight = 0
    private var cursorX = 0f
    private var cursorY = 0f

    private var windowManager: WindowManager? = null
    private var overlayView: View? = null
    private var overlayParams: WindowManager.LayoutParams? = null

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this

        // canPerformGestures/canRetrieveWindowContent are also declared in
        // res/xml/accessibility_service_config.xml (referenced from the
        // manifest's <service> entry) — setting them again here at
        // runtime is redundant on most versions but harmless, and makes
        // this file self-documenting about what it actually needs.
        val info = serviceInfo ?: AccessibilityServiceInfo()
        info.eventTypes = AccessibilityEvent.TYPES_ALL_MASK
        info.feedbackType = AccessibilityServiceInfo.FEEDBACK_GENERIC
        info.flags = AccessibilityServiceInfo.DEFAULT or
                AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
        // Android 13+: lets us type into the focused field like a keyboard does.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            info.flags = info.flags or AccessibilityServiceInfo.FLAG_INPUT_METHOD_EDITOR
        }
        serviceInfo = info

        Log.i(TAG, "TouchBridge accessibility service connected (input v2)")
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // We don't react to accessibility events — this service only
        // performs actions on command from handleCommand(), it doesn't
        // need to observe anything.
    }

    override fun onInterrupt() {}

    override fun onUnbind(intent: Intent?): Boolean {
        instance = null
        removeOverlay()
        /// Removes the on-screen cursor. The next mouse move draws it again.
        fun hideCursor() {
            mainHandler.post { removeOverlay() }
        }
        removeRotationLock()
        return super.onUnbind(intent)
    }

    // ── Entry point, called from MainActivity's MethodChannel handler ──────
    fun handleCommand(cmd: String) {
        // Typed text and pointer movement are deliberately left out of the log.
        if (!cmd.startsWith("kb:") && !cmd.startsWith("key:") && !cmd.startsWith("mouse_move")) {
            Log.i(TAG, "Command: $cmd")
        }
        try {
            when {
                cmd == "mouse_click" -> dispatchTap(cursorX, cursorY)
                cmd == "mouse_right_click" -> dispatchLongPress(cursorX, cursorY)
                cmd == "mouse_double_click" -> dispatchDoubleTap(cursorX, cursorY)
                cmd.startsWith("mouse_move_abs:") -> handleMouseMoveAbsolute(cmd.removePrefix("mouse_move_abs:"))
                cmd.startsWith("mouse_move:") -> handleMouseMove(cmd.removePrefix("mouse_move:"))
                cmd.startsWith("mouse_swipe:") -> handleSwipe(cmd.removePrefix("mouse_swipe:"))
                cmd.startsWith("kb:") -> handleKeyboard(cmd.removePrefix("kb:"))
                cmd.startsWith("scroll:") -> handleScroll(cmd.removePrefix("scroll:"))
                cmd.startsWith("key:") -> typeText(cmd.removePrefix("key:"))
                cmd.startsWith("shortcut:") -> handleShortcut(cmd.removePrefix("shortcut:"))
                cmd == "open_browser" -> openBrowser()
                cmd == "open_terminal" -> openTerminal()
                cmd == "custom:open_folder" -> openFolder()
                cmd == "media_play_pause" -> mediaKey(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE)
                cmd == "volume_up" -> volumeUp()
                cmd == "volume_down" -> volumeDown()
                cmd == "nav_back" -> performGlobalAction(GLOBAL_ACTION_BACK)
                cmd == "nav_home" -> performGlobalAction(GLOBAL_ACTION_HOME)
                cmd == "nav_overview" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
                // The power menu, not an instant lock: locking ends screen
                // sharing on Android 15+.
                cmd == "power_menu" -> performGlobalAction(GLOBAL_ACTION_POWER_DIALOG)
                cmd == "rotate_left" -> rotate(-1)
                cmd == "rotate_right" -> rotate(1)
                cmd == "volume_mute" -> volumeMute()
                else -> Log.i(TAG, "Unhandled command: $cmd")
            }
        } catch (e: Exception) {
            // One bad/unsupported command should never take the whole
            // service down — log and move on to the next one.
            Log.e(TAG, "Error handling command '$cmd'", e)
        }
    }

    // ── Virtual cursor ──────────────────────────────────────────────────────
    // Real size of the whole display (including status/navigation bars), the
    // same area the screen capture shows. Re-read every time so rotation works.
    private fun ensureScreenSize() {
        val metrics = DisplayMetrics()
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        @Suppress("DEPRECATION")
        wm.defaultDisplay.getRealMetrics(metrics)
        val first = screenWidth == 0
        screenWidth = metrics.widthPixels
        screenHeight = metrics.heightPixels
        if (first) {
            cursorX = screenWidth / 2f
            cursorY = screenHeight / 2f
        }
    }

    /// Converts a 0..1 position in the transmitted frame to screen pixels,
    /// allowing for the thin black bars the mirror adds when the frame's
    /// aspect ratio was rounded for the encoder.
    private fun toScreen(fx: Float, fy: Float): Pair<Float, Float> {
        ensureScreenSize()
        var x = fx * screenWidth
        var y = fy * screenHeight
        val fw = ScreenCaptureService.frameWidth
        val fh = ScreenCaptureService.frameHeight
        if (fw > 0 && fh > 0) {
            val s = minOf(fw.toFloat() / screenWidth, fh.toFloat() / screenHeight)
            x = (fx * fw - (fw - screenWidth * s) / 2f) / s
            y = (fy * fh - (fh - screenHeight * s) / 2f) / s
        }
        return Pair(x.coerceIn(0f, (screenWidth - 1).toFloat()), y.coerceIn(0f, (screenHeight - 1).toFloat()))
    }

    /// mouse_swipe:x1,y1,x2,y2,ms — a mouse drag (or press-and-hold) on the viewer.
    private fun handleSwipe(payload: String) {
        val p = payload.split(",").mapNotNull { it.toFloatOrNull() }
        if (p.size != 5) return
        val (x1, y1) = toScreen(p[0], p[1])
        val (x2, y2) = toScreen(p[2], p[3])
        val path = Path().apply {
            moveTo(x1, y1)
            if (x1 != x2 || y1 != y2) lineTo(x2, y2)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, p[4].toLong().coerceIn(50L, 3000L))
        perform(stroke)
        cursorX = x2
        cursorY = y2
        updateOverlayPosition()
    }

    /// kb:<mods>|<key> — the laptop's physical keyboard.
    private fun handleKeyboard(payload: String) {
        val sep = payload.indexOf('|')
        if (sep < 0) return
        val mods = payload.substring(0, sep).split(",")
        val key = payload.substring(sep + 1)
        if (mods.any { it == "ctrl" || it == "alt" || it == "meta" }) return // no Android equivalent
        val code = when (key) {
            "delete" -> KeyEvent.KEYCODE_FORWARD_DEL
            "tab" -> KeyEvent.KEYCODE_TAB
            "up" -> KeyEvent.KEYCODE_DPAD_UP
            "down" -> KeyEvent.KEYCODE_DPAD_DOWN
            "left" -> KeyEvent.KEYCODE_DPAD_LEFT
            "right" -> KeyEvent.KEYCODE_DPAD_RIGHT
            "home" -> KeyEvent.KEYCODE_MOVE_HOME
            "end" -> KeyEvent.KEYCODE_MOVE_END
            else -> null
        }
        if (code != null) {
            sendKey(code)
            return
        }
        when {
            key == "space" -> typeText(" ")
            key == "backspace" -> backspace()
            key == "esc" -> performGlobalAction(GLOBAL_ACTION_BACK)
            key == "enter" -> pressEnter()
            key.codePointCount(0, key.length) == 1 -> typeText(key)
        }
    }

    /// The keyboard connection of the focused field, if a field is active.
    private fun liveInput() = inputMethod?.takeIf { it.currentInputStarted }?.currentInputConnection

    private fun sendKey(code: Int) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val ic = liveInput() ?: return
        ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, code))
        ic.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP, code))
    }

    private fun pressEnter() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val method = inputMethod
            val ic = liveInput()
            if (method != null && ic != null) {
                val options = method.currentInputEditorInfo?.imeOptions ?: 0
                val action = options and EditorInfo.IME_MASK_ACTION
                val multiLine = options and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0
                if (!multiLine && action != EditorInfo.IME_ACTION_NONE &&
                    action != EditorInfo.IME_ACTION_UNSPECIFIED) {
                    ic.performEditorAction(action)
                } else {
                    sendKey(KeyEvent.KEYCODE_ENTER)
                }
                return
            }
        }
        val node = findFocusedEditable() ?: return
        if (node.isMultiLine) {
            typeText("\n")
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
        }
    }

    /// The field's real contents (an empty field reports its hint as text).
    private fun currentText(node: AccessibilityNodeInfo): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && node.isShowingHintText) return ""
        return node.text?.toString() ?: ""
    }

    private fun handleMouseMove(payload: String) {
        val parts = payload.split(",")
        if (parts.size != 2) return
        val dx = parts[0].toFloatOrNull() ?: return
        val dy = parts[1].toFloatOrNull() ?: return
        ensureScreenSize()
        // Deltas arrive in units of whatever frame the client actually
        // measured against (ClientPage.js's sendMouseMove uses the
        // received image's natural size), which is the DOWNSCALED
        // transmitted frame, not this device's real pixel grid, whenever
        // ScreenCaptureService is sending frames below native resolution.
        // Scale back up so the cursor moves the correct physical distance
        // regardless of what size frames are currently being sent.
        val scale = ScreenCaptureService.captureScaleFactor
        cursorX = (cursorX + dx * scale).coerceIn(0f, (screenWidth - 1).toFloat())
        cursorY = (cursorY + dy * scale).coerceIn(0f, (screenHeight - 1).toFloat())
        updateOverlayPosition()
    }

    /// Preferred over handleMouseMove: the client computes exactly where
    /// within the received image the pointer tip is (0.0-1.0 fractions,
    /// independent of transmitted resolution or zoom) and sends that
    /// directly, so the virtual cursor is set in one shot with no
    /// accumulated delta error — every event is independently correct,
    /// nothing can drift out of sync over a session the way relative
    /// deltas could.
    private fun handleMouseMoveAbsolute(payload: String) {
        val parts = payload.split(",")
        if (parts.size != 2) return
        val fx = parts[0].toFloatOrNull() ?: return
        val fy = parts[1].toFloatOrNull() ?: return
        val (x, y) = toScreen(fx, fy)
        cursorX = x
        cursorY = y
        updateOverlayPosition()
    }

    /// Scroll wheel — simulated as a short swipe gesture at the current
    /// cursor position, since that's the only scroll-equivalent
    /// AccessibilityService can dispatch without needing a specific
    /// scrollable node target. Wheel "scroll down" (positive vNotches,
    /// wanting to see content further down) maps to the opposite-signed
    /// swipe direction — dragging a finger UP moves the viewport DOWN —
    /// same relationship a real touchscreen scroll has.
    private fun handleScroll(payload: String) {
        val parts = payload.split(",")
        if (parts.size != 2) return
        val hNotches = parts[0].toIntOrNull() ?: return
        val vNotches = parts[1].toIntOrNull() ?: return
        if (hNotches == 0 && vNotches == 0) return
        ensureScreenSize()

        val perNotch = 140f
        val dx = -hNotches * perNotch
        val dy = -vNotches * perNotch

        val startX = cursorX
        val startY = cursorY
        val endX = (startX + dx).coerceIn(0f, (screenWidth - 1).toFloat())
        val endY = (startY + dy).coerceIn(0f, (screenHeight - 1).toFloat())

        val path = Path().apply {
            moveTo(startX, startY)
            lineTo(endX, endY)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0, 180L)
        perform(stroke)
    }

    private fun perform(stroke: GestureDescription.StrokeDescription) {
        val callback = object : GestureResultCallback() {
            override fun onCompleted(gestureDescription: GestureDescription?) {
                Log.i(TAG, "Gesture completed at cursor $cursorX,$cursorY")
            }

            override fun onCancelled(gestureDescription: GestureDescription?) {
                Log.w(TAG, "Gesture cancelled by Android")
            }
        }
        val accepted = dispatchGesture(
            GestureDescription.Builder().addStroke(stroke).build(), callback, null)
        if (!accepted) Log.w(TAG, "Gesture rejected: turn the Accessibility Service off and on")
    }

    // ── Gestures ─────────────────────────────────────────────────────────
    private fun dispatchTap(x: Float, y: Float, holdMs: Long = 60) {
        if (x <= 0f && y <= 0f && screenWidth == 0) ensureScreenSize()
        val path = Path().apply { moveTo(x, y) }
        val stroke = GestureDescription.StrokeDescription(path, 0, holdMs)
        perform(stroke)
    }

    private fun dispatchLongPress(x: Float, y: Float) {
        // Long enough to register as a long-press across launchers/apps
        // without feeling like a stuck touch.
        val path = Path().apply { moveTo(x, y) }
        val stroke = GestureDescription.StrokeDescription(path, 0, 600L)
        perform(stroke)
    }

    private fun dispatchDoubleTap(x: Float, y: Float) {
        dispatchTap(x, y)
        mainHandler.postDelayed({ dispatchTap(x, y) }, 120)
    }

    // ── Text input ───────────────────────────────────────────────────────
    private fun findFocusedEditable(): AccessibilityNodeInfo? {
        rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            ?.let { if (it.isEditable) return it }
        // The active window can be the on-screen keyboard: look in the others.
        for (window in windows) {
            val node = window.root?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
            if (node != null && node.isEditable) return node
        }
        val root = rootInActiveWindow ?: return null
        return findFocusRecursive(root)
    }

    private fun findFocusRecursive(node: AccessibilityNodeInfo): AccessibilityNodeInfo? {
        if (node.isFocused && node.isEditable) return node
        for (i in 0 until node.childCount) {
            val child = node.getChild(i) ?: continue
            val result = findFocusRecursive(child)
            if (result != null) return result
            @Suppress("DEPRECATION")
            child.recycle()
        }
        return null
    }

    private fun setNodeText(node: AccessibilityNodeInfo, newText: String) {
        val args = Bundle()
        args.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, newText)
        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
    }

    private fun typeText(text: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val ic = liveInput()
            if (ic != null) {
                ic.commitText(text, 1, null)
                return
            }
        }
        val node = findFocusedEditable()
        if (node == null) {
            Log.w(TAG, "No focused editable field — can't type '$text'")
            return
        }
        setNodeText(node, currentText(node) + text)
        @Suppress("DEPRECATION")
        node.recycle()
    }

    private fun backspace() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            liveInput() != null) {
            sendKey(KeyEvent.KEYCODE_DEL) // also removes a selection
            return
        }
        val node = findFocusedEditable() ?: return
        val current = currentText(node)
        if (current.isNotEmpty()) setNodeText(node, current.dropLast(1))
        @Suppress("DEPRECATION")
        node.recycle()
    }

    // ── Shortcuts — only the ones with a real Android equivalent ───────────
    private fun handleShortcut(name: String) {
        when (name) {
            "backspace" -> backspace()
            "escape" -> performGlobalAction(GLOBAL_ACTION_BACK)
            "win_d", "super", "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
            "alt_tab" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            "print_screen" -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    performGlobalAction(GLOBAL_ACTION_TAKE_SCREENSHOT)
                } else {
                    Log.i(TAG, "print_screen needs Android 9+ — ignored")
                }
            }
            else -> Log.i(
                TAG,
                "Shortcut '$name' has no Android equivalent (arrow keys, ctrl/alt " +
                        "combos, F-keys, etc. don't map to anything on this platform) — ignored"
            )
        }
    }

    // ── App/utility commands ────────────────────────────────────────────────
    private fun openBrowser() {
        try {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse("https://www.google.com"))
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
        } catch (e: Exception) {
            Log.w(TAG, "Could not open a browser", e)
        }
    }

    private fun openTerminal() {
        val intent = packageManager.getLaunchIntentForPackage("com.termux")
        if (intent != null) {
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
        } else {
            Log.i(TAG, "open_terminal requested — no terminal app (e.g. Termux) is installed")
        }
    }

    private fun openFolder() {
        try {
            val intent = Intent(Intent.ACTION_VIEW)
            intent.setDataAndType(
                Uri.parse("content://com.android.externalstorage.documents/root/primary"),
                "vnd.android.document/root"
            )
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            startActivity(intent)
        } catch (e: Exception) {
            Log.w(TAG, "Could not open a file manager", e)
        }
    }

    private fun mediaKey(keyCode: Int) {
        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN, keyCode))
        am.dispatchMediaKeyEvent(KeyEvent(KeyEvent.ACTION_UP, keyCode))
    }

    // adjustVolume changes whatever the phone's own volume keys would change
    // right now (media, ring or call).
    private fun volumeUp() = changeVolume(AudioManager.ADJUST_RAISE)

    private fun volumeDown() = changeVolume(AudioManager.ADJUST_LOWER)

    private fun changeVolume(direction: Int) {
        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        am.adjustVolume(direction, AudioManager.FLAG_SHOW_UI)
        Log.i(TAG, "Media volume now ${am.getStreamVolume(AudioManager.STREAM_MUSIC)}")
    }

    // ── Rotation ─────────────────────────────────────────────────────────
    // An invisible overlay that asks for an orientation turns the whole screen.
    // Some apps and large-screen devices ignore it. Back at portrait the
    // overlay is removed, so normal auto-rotate works again.
    private var rotationView: View? = null
    private var rotationStep = 0

    private fun rotate(direction: Int) {
        val orientations = intArrayOf(
            ActivityInfo.SCREEN_ORIENTATION_PORTRAIT,
            ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE,
            ActivityInfo.SCREEN_ORIENTATION_REVERSE_PORTRAIT,
            ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
        )
        rotationStep = Math.floorMod(rotationStep + direction, orientations.size)
        removeRotationLock()
        if (rotationStep == 0) return
        val params = WindowManager.LayoutParams(
            0, 0,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
            PixelFormat.TRANSLUCENT
        )
        params.screenOrientation = orientations[rotationStep]
        val view = View(this)
        (getSystemService(Context.WINDOW_SERVICE) as WindowManager).addView(view, params)
        rotationView = view
    }

    private fun removeRotationLock() {
        val view = rotationView ?: return
        try {
            (getSystemService(Context.WINDOW_SERVICE) as WindowManager).removeView(view)
        } catch (_: Exception) {
        }
        rotationView = null
    }

    private fun volumeMute() {
        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        am.adjustStreamVolume(AudioManager.STREAM_MUSIC, AudioManager.ADJUST_TOGGLE_MUTE, AudioManager.FLAG_SHOW_UI)
    }

    // ── Optional visual cursor overlay ──────────────────────────────────────
    private fun ensureOverlay() {
        if (overlayView != null) return

        windowManager = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val cursor = CursorView(this)
        val size = (28 * resources.displayMetrics.density).toInt()
        val params = WindowManager.LayoutParams(
            size, size,
            WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        )
        params.gravity = Gravity.TOP or Gravity.START
        // Same origin as the captured screen, including the notch / status bar.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            params.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }

        try {
            windowManager?.addView(cursor, params)
            overlayView = cursor
            overlayParams = params
        } catch (e: Exception) {
            // Permission not actually granted despite canDrawOverlays()
            // saying so (some OEM skins lie), or some other WM rejection
            // — the cursor is cosmetic, so just skip it silently.
            Log.w(TAG, "Could not add cursor overlay", e)
        }
    }

    private fun updateOverlayPosition() {
        ensureOverlay()
        val view = overlayView ?: return
        val params = overlayParams ?: return
        params.x = cursorX.toInt()
        params.y = cursorY.toInt()
        try {
            windowManager?.updateViewLayout(view, params)
        } catch (_: Exception) {
            // view/window already gone — next mouse_move will recreate it
        }
    }

    private fun removeOverlay() {
        val view = overlayView ?: return
        try {
            windowManager?.removeView(view)
        } catch (_: Exception) {
        }
        overlayView = null
        overlayParams = null
    }
}

/// A hand-drawn arrow-pointer shape (white fill, black outline) instead of
/// a plain colored square — the point of the overlay is to show a local
/// person watching the phone something recognizable as "this is the
/// cursor," not just a colored blob. The tip of the arrow is drawn at this
/// view's own local (0,0) — its top-left corner — which is deliberate:
/// ensureOverlay() positions the view's top-left directly at
/// (cursorX, cursorY), so the tip is exactly the cursor's hotspot, the
/// same way a real desktop cursor's hotspot is its tip, not its center.
private class CursorView(context: Context) : View(context) {
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        style = Paint.Style.FILL
    }
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.BLACK
        style = Paint.Style.STROKE
        strokeWidth = 1.5f * context.resources.displayMetrics.density
    }
    private val path = Path()

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val w = width.toFloat()
        val h = height.toFloat()
        if (w == 0f || h == 0f) return

        path.reset()
        path.moveTo(0f, 0f)
        path.lineTo(0f, h * 0.75f)
        path.lineTo(w * 0.22f, h * 0.58f)
        path.lineTo(w * 0.38f, h)
        path.lineTo(w * 0.55f, h * 0.92f)
        path.lineTo(w * 0.35f, h * 0.5f)
        path.lineTo(w * 0.62f, h * 0.5f)
        path.close()

        canvas.drawPath(path, fillPaint)
        canvas.drawPath(path, strokePaint)
    }
}