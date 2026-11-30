package net.oxog.phonebox.deskpanel.sidepane

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.hardware.SensorManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.OrientationEventListener
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import net.oxog.phonebox.deskpanel.AgentLink
import java.lang.ref.WeakReference
import kotlin.concurrent.thread
import kotlin.math.roundToInt

/**
 * Embedded native MediaCodec second-screen activity for PhoneBox (SidePane).
 * Extends plain android.app.Activity (API 21+, zero AppCompat/Material dependencies).
 *
 * Swipe down from the top edge (or press Back) to reveal the floating control pill
 * and return to PhoneBox, which also notifies the macOS agent to tear down the virtual display.
 */
class SidePaneActivity : Activity(), SurfaceHolder.Callback {

    private lateinit var surfaceView: SurfaceView
    private lateinit var controlBar: LinearLayout
    private lateinit var statusLabel: TextView
    private lateinit var orientButton: Button
    private lateinit var reconnectOverlay: LinearLayout
    private lateinit var reconnectLabel: TextView

    private var streamClient: StreamClient? = null
    private var touchHandler: TouchInputHandler? = null
    private var orientationListener: OrientationEventListener? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val hideControlsRunnable = Runnable { setControlsVisible(false) }

    private var orientMode = "auto" // "auto" | "landscape" | "portrait"
    private var lastPhysicalRotationDeg = 0
    private var lastSentWidth = 0
    private var lastSentHeight = 0
    private var topSwipeStartY = -1f
    private var notifyAgentOnFinish = true

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        activeInstance = WeakReference(this)

        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        val root = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK)
        }

        surfaceView = SurfaceView(this).apply {
            holder.addCallback(this@SidePaneActivity)
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }
        root.addView(surfaceView)

        val dp = resources.displayMetrics.density
        fun dpPx(v: Int): Int = (v * dp).roundToInt()

        // Calm connecting / reconnecting overlay (hidden as soon as SERVER_HELLO arrives)
        reconnectOverlay = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setBackgroundColor(Color.argb(215, 10, 12, 16))
            setPadding(dpPx(28), dpPx(24), dpPx(28), dpPx(24))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        }
        val titleView = TextView(this).apply {
            text = "Second Screen (SidePane)"
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            gravity = Gravity.CENTER
        }
        reconnectLabel = TextView(this).apply {
            text = "Connecting to Mac…"
            setTextColor(Color.rgb(170, 180, 196))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            gravity = Gravity.CENTER
            setPadding(0, dpPx(8), 0, dpPx(18))
        }
        val overlayBackBtn = makePillButton("Back to PhoneBox", accent = true) {
            stopAndReturnToPhoneBox()
        }
        reconnectOverlay.addView(titleView)
        reconnectOverlay.addView(reconnectLabel)
        reconnectOverlay.addView(overlayBackBtn)
        root.addView(reconnectOverlay)

        // Floating top-edge control pill (revealed on top-edge swipe down)
        controlBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dpPx(14), dpPx(8), dpPx(14), dpPx(8))
            background = GradientDrawable().apply {
                setColor(Color.argb(225, 18, 22, 29))
                cornerRadius = dpPx(24).toFloat()
                setStroke(dpPx(1), Color.argb(90, 255, 255, 255))
            }
            visibility = View.GONE
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.CENTER_HORIZONTAL
            ).apply {
                topMargin = dpPx(14)
            }
        }
        statusLabel = TextView(this).apply {
            text = "SidePane"
            setTextColor(Color.rgb(215, 222, 232))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(0, 0, dpPx(10), 0)
        }
        orientButton = makePillButton("Auto", accent = false) {
            cycleOrientationMode()
            scheduleHideControls()
        }
        val backBtn = makePillButton("Back to PhoneBox", accent = true) {
            stopAndReturnToPhoneBox()
        }
        controlBar.addView(statusLabel)
        controlBar.addView(orientButton)
        controlBar.addView(View(this).apply {
            layoutParams = LinearLayout.LayoutParams(dpPx(8), dpPx(1))
        })
        controlBar.addView(backBtn)
        root.addView(controlBar)

        setContentView(root)
        applyImmersiveFullscreen()

        touchHandler = TouchInputHandler { payload ->
            streamClient?.sendTouch(payload)
        }

        val edgeThresholdPx = dpPx(64).toFloat()
        val swipeDistancePx = dpPx(36).toFloat()
        surfaceView.setOnTouchListener { view, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    topSwipeStartY = if (event.y <= edgeThresholdPx) event.y else -1f
                }
                MotionEvent.ACTION_MOVE -> {
                    if (topSwipeStartY >= 0f && (event.y - topSwipeStartY) >= swipeDistancePx) {
                        topSwipeStartY = -1f
                        setControlsVisible(true)
                        return@setOnTouchListener true
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    topSwipeStartY = -1f
                }
            }
            touchHandler?.onTouch(view, event) ?: false
        }

        setupOrientationListener()
        startStream()
    }

    private fun makePillButton(label: String, accent: Boolean, onClick: () -> Unit): Button {
        val dp = resources.displayMetrics.density
        return Button(this).apply {
            text = label
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setTextColor(if (accent) Color.rgb(6, 43, 38) else Color.WHITE)
            setPadding((14 * dp).roundToInt(), (6 * dp).roundToInt(), (14 * dp).roundToInt(), (6 * dp).roundToInt())
            minHeight = 0
            minimumHeight = 0
            minWidth = 0
            minimumWidth = 0
            background = GradientDrawable().apply {
                setColor(if (accent) Color.rgb(45, 212, 191) else Color.rgb(38, 45, 58))
                cornerRadius = 18 * dp
            }
            setOnClickListener { onClick() }
        }
    }

    private fun startStream() {
        val hosts = intent.getStringArrayListExtra(EXTRA_HOSTS) ?: arrayListOf("127.0.0.1")
        val port = intent.getIntExtra(EXTRA_PORT, SidePaneProtocol.DEFAULT_PORT)
        val transport = intent.getStringExtra(EXTRA_TRANSPORT) ?: "usb"
        val preferHevc = intent.getBooleanExtra(EXTRA_PREFER_HEVC, true)
        val batterySaver = intent.getBooleanExtra(EXTRA_BATTERY_SAVER, false)

        val dm = resources.displayMetrics
        val width = (dm.widthPixels and 1.inv()).coerceAtLeast(640)
        val height = (dm.heightPixels and 1.inv()).coerceAtLeast(360)
        val dpi = dm.densityDpi.coerceAtLeast(160)
        val rates = supportedRefreshRates()
        val preferredRate = if (batterySaver) 60 else (rates.maxOrNull() ?: 60).coerceAtMost(120)
        val orientation = if (width >= height) "landscape" else "portrait"
        lastSentWidth = width
        lastSentHeight = height

        val config = StreamConfig(
            hosts = hosts,
            port = port,
            transport = transport,
            width = width,
            height = height,
            dpi = dpi,
            supportedRefreshRates = rates,
            preferredRefreshRate = preferredRate,
            preferHevc = preferHevc,
            batterySaver = batterySaver,
            orientation = orientation,
            physicalRotationDeg = lastPhysicalRotationDeg,
            rotationLocked = orientMode != "auto"
        )

        streamClient = StreamClient(
            initialConfig = config,
            surfaceProvider = { surfaceView.holder?.surface },
            onStatusUpdate = { text, connected ->
                mainHandler.post {
                    statusLabel.text = text
                    reconnectLabel.text = text
                    reconnectOverlay.visibility = if (connected) View.GONE else View.VISIBLE
                }
            },
            onOrientationModeChanged = { mode ->
                mainHandler.post { applyOrientationMode(mode) }
            }
        ).also { it.start() }
    }

    @Suppress("DEPRECATION")
    private fun supportedRefreshRates(): List<Int> {
        val rates = linkedSetOf<Int>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val modes = windowManager.defaultDisplay?.supportedModes
            modes?.forEach { m ->
                val hz = m.refreshRate.roundToInt()
                if (hz in 30..144) rates.add(hz)
            }
        }
        if (rates.isEmpty()) {
            val hz = (windowManager.defaultDisplay?.refreshRate ?: 60f).roundToInt().coerceIn(30, 120)
            rates.add(hz)
        }
        return rates.sorted()
    }

    private fun setupOrientationListener() {
        orientationListener = object : OrientationEventListener(this, SensorManager.SENSOR_DELAY_NORMAL) {
            override fun onOrientationChanged(angle: Int) {
                if (angle == ORIENTATION_UNKNOWN) return
                val snapped = when {
                    angle >= 315 || angle < 45 -> 0
                    angle in 45 until 135 -> 90
                    angle in 135 until 225 -> 180
                    else -> 270
                }
                if (snapped != lastPhysicalRotationDeg) {
                    lastPhysicalRotationDeg = snapped
                    if (orientMode == "auto") {
                        sendCurrentDisplaySize()
                    }
                }
            }
        }.also {
            if (it.canDetectOrientation()) it.enable()
        }
    }

    private fun cycleOrientationMode() {
        val next = when (orientMode) {
            "auto" -> "landscape"
            "landscape" -> "portrait"
            else -> "auto"
        }
        applyOrientationMode(next)
    }

    private fun applyOrientationMode(mode: String) {
        orientMode = when (mode.lowercase()) {
            "landscape" -> "landscape"
            "portrait" -> "portrait"
            else -> "auto"
        }
        orientButton.text = when (orientMode) {
            "landscape" -> "Land"
            "portrait" -> "Port"
            else -> "Auto"
        }
        requestedOrientation = when (orientMode) {
            "landscape" -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            "portrait" -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
            else -> ActivityInfo.SCREEN_ORIENTATION_FULL_SENSOR
        }
        sendCurrentDisplaySize()
    }

    private fun sendCurrentDisplaySize() {
        val w = (surfaceView.width.takeIf { it > 0 } ?: resources.displayMetrics.widthPixels) and 1.inv()
        val h = (surfaceView.height.takeIf { it > 0 } ?: resources.displayMetrics.heightPixels) and 1.inv()
        if (w < 320 || h < 320) return
        if (w == lastSentWidth && h == lastSentHeight && orientMode == "auto") return
        lastSentWidth = w
        lastSentHeight = h
        val orient = if (w >= h) "landscape" else "portrait"
        streamClient?.sendDisplayUpdate(
            width = w,
            height = h,
            orientation = orient,
            physicalRotationDeg = lastPhysicalRotationDeg,
            rotationLocked = orientMode != "auto"
        )
    }

    private fun setControlsVisible(visible: Boolean) {
        mainHandler.removeCallbacks(hideControlsRunnable)
        controlBar.visibility = if (visible) View.VISIBLE else View.GONE
        if (visible) scheduleHideControls()
    }

    private fun scheduleHideControls() {
        mainHandler.removeCallbacks(hideControlsRunnable)
        mainHandler.postDelayed(hideControlsRunnable, 4_000L)
    }

    private fun stopAndReturnToPhoneBox() {
        notifyAgentOnFinish = true
        finish()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        applyImmersiveFullscreen()
        mainHandler.postDelayed({ sendCurrentDisplaySize() }, 120L)
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        streamClient?.requestKeyframe()
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        sendCurrentDisplaySize()
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {}

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        stopAndReturnToPhoneBox()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) applyImmersiveFullscreen()
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(hideControlsRunnable)
        orientationListener?.disable()
        orientationListener = null
        streamClient?.stop()
        streamClient = null
        if (activeInstance?.get() === this) activeInstance = null
        if (notifyAgentOnFinish) {
            val appCtx = applicationContext
            thread(name = "SidePane-StopAgent", isDaemon = true) {
                try {
                    val link = AgentLink(appCtx)
                    try {
                        val r = link.request("POST", "/api/sidepane/stop", readTimeoutMs = 3000)
                        try { r.body.close() } catch (_: Exception) {}
                    } finally {
                        link.close()
                    }
                } catch (_: Exception) {
                }
            }
        }
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun applyImmersiveFullscreen() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.setDecorFitsSystemWindows(false)
            runCatching { window.insetsController }?.getOrNull()?.let { c ->
                c.hide(WindowInsets.Type.statusBars() or WindowInsets.Type.navigationBars())
                c.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            window.decorView.systemUiVisibility = (
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                    or View.SYSTEM_UI_FLAG_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                    or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                    or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                    or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                )
        }
    }

    companion object {
        private const val EXTRA_HOSTS = "hosts"
        private const val EXTRA_PORT = "port"
        private const val EXTRA_TRANSPORT = "transport"
        private const val EXTRA_PREFER_HEVC = "prefer_hevc"
        private const val EXTRA_BATTERY_SAVER = "battery_saver"

        @Volatile private var activeInstance: WeakReference<SidePaneActivity>? = null

        fun launch(
            context: Context,
            hosts: List<String>,
            port: Int,
            transport: String,
            preferHevc: Boolean,
            batterySaver: Boolean
        ) {
            val i = Intent(context, SidePaneActivity::class.java).apply {
                putStringArrayListExtra(EXTRA_HOSTS, ArrayList(hosts))
                putExtra(EXTRA_PORT, port)
                putExtra(EXTRA_TRANSPORT, transport)
                putExtra(EXTRA_PREFER_HEVC, preferHevc)
                putExtra(EXTRA_BATTERY_SAVER, batterySaver)
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }
            context.startActivity(i)
        }

        /** Called when the macOS agent stops SidePane remotely (via SSE) so we return cleanly without re-POSTing stop. */
        fun closeActive() {
            val act = activeInstance?.get() ?: return
            act.notifyAgentOnFinish = false
            act.runOnUiThread {
                if (!act.isFinishing) act.finish()
            }
        }
    }
}
