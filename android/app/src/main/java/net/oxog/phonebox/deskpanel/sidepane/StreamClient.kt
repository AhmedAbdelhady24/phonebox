package net.oxog.phonebox.deskpanel.sidepane

import android.os.Build
import android.view.Surface
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.OutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

data class StreamConfig(
    val hosts: List<String>,
    val port: Int = SidePaneProtocol.DEFAULT_PORT,
    val transport: String,
    val width: Int,
    val height: Int,
    val dpi: Int,
    val supportedRefreshRates: List<Int>,
    val preferredRefreshRate: Int,
    val preferHevc: Boolean,
    val batterySaver: Boolean,
    val orientation: String,
    val physicalRotationDeg: Int = 0,
    val rotationLocked: Boolean = false
)

/**
 * Manages the TCP connection to SidePaneHelper (USB via 127.0.0.1 adb reverse or Wi-Fi),
 * automatic reconnection, MediaCodec feeding, orientation sync, and telemetry.
 */
class StreamClient(
    private val initialConfig: StreamConfig,
    private val surfaceProvider: () -> Surface?,
    private val onStatusUpdate: (String, Boolean) -> Unit,
    private val onOrientationModeChanged: (String) -> Unit = {}
) {
    private val running = AtomicBoolean(false)
    private val sendQueue = LinkedBlockingQueue<Packet>(256)
    private val decoder = VideoDecoder()

    @Volatile private var socket: Socket? = null
    @Volatile private var activeConfig: StreamConfig = initialConfig
    @Volatile private var lastRttMs: Double = 0.0
    @Volatile private var activeCodecHevc: Boolean = false
    @Volatile private var activeWidth: Int = initialConfig.width
    @Volatile private var activeHeight: Int = initialConfig.height

    fun start() {
        if (!running.compareAndSet(false, true)) return
        thread(name = "SidePane-ClientLoop", isDaemon = true) {
            runReconnectLoop()
        }
    }

    fun stop() {
        running.set(false)
        closeSocket()
        decoder.release()
    }

    fun sendTouch(touch: TouchPayload) {
        if (!running.get()) return
        sendQueue.offer(Packet(type = SidePaneProtocol.TYPE_TOUCH_INPUT, payload = touch.toBytes()))
    }

    fun sendDisplayUpdate(
        width: Int,
        height: Int,
        orientation: String,
        physicalRotationDeg: Int? = null,
        rotationLocked: Boolean? = null
    ) {
        val evenW = (width and 1.inv()).coerceAtLeast(640)
        val evenH = (height and 1.inv()).coerceAtLeast(360)
        activeConfig = activeConfig.copy(
            width = evenW,
            height = evenH,
            orientation = orientation,
            physicalRotationDeg = physicalRotationDeg ?: activeConfig.physicalRotationDeg,
            rotationLocked = rotationLocked ?: activeConfig.rotationLocked
        )

        val json = JSONObject().apply {
            put("width", evenW)
            put("height", evenH)
            put("orientation", orientation)
            if (physicalRotationDeg != null) put("physicalRotationDeg", physicalRotationDeg)
            if (rotationLocked != null) put("rotationLocked", rotationLocked)
            put("refreshRate", activeConfig.preferredRefreshRate)
            put("batterySaver", activeConfig.batterySaver)
        }
        sendQueue.offer(
            Packet(
                type = SidePaneProtocol.TYPE_DISPLAY_UPDATE,
                payload = json.toString().toByteArray(Charsets.UTF_8)
            )
        )
    }

    fun requestKeyframe() {
        sendQueue.offer(Packet(type = SidePaneProtocol.TYPE_KEYFRAME_REQUEST))
    }

    private fun runReconnectLoop() {
        var backoffMs = 400L
        var hostIdx = 0
        while (running.get()) {
            val hosts = activeConfig.hosts.ifEmpty { listOf("127.0.0.1") }
            val host = hosts[hostIdx % hosts.size]
            hostIdx++
            try {
                onStatusUpdate("Connecting to $host:${activeConfig.port}…", false)
                val sock = Socket()
                sock.tcpNoDelay = true
                sock.connect(InetSocketAddress(host, activeConfig.port), 2_500)
                socket = sock
                backoffMs = 400L

                val out = sock.getOutputStream()
                val input = DataInputStream(BufferedInputStream(sock.getInputStream(), 65_536))

                sendQueue.clear()
                sendClientHello(out)

                val writerThread = thread(name = "SidePane-Writer", isDaemon = true) {
                    runWriter(out)
                }
                val statsThread = thread(name = "SidePane-Stats", isDaemon = true) {
                    runStatsLoop()
                }

                try {
                    while (running.get() && !sock.isClosed) {
                        val pkt = Packet.readFrom(input)
                        handlePacket(pkt)
                    }
                } finally {
                    writerThread.interrupt()
                    statsThread.interrupt()
                    closeSocket()
                    decoder.release()
                }
            } catch (e: Exception) {
                if (!running.get()) break
                onStatusUpdate("Reconnecting…", false)
                try {
                    Thread.sleep(backoffMs)
                } catch (_: InterruptedException) {
                    break
                }
                backoffMs = (backoffMs * 2).coerceAtMost(2_000L)
            }
        }
    }

    private fun sendClientHello(out: OutputStream) {
        val cfg = activeConfig
        val supportsHevc = cfg.preferHevc && VideoDecoder.supportsHevcHardware()
        val hello = JSONObject().apply {
            put("protocolVersion", 1)
            put("deviceName", "${Build.MANUFACTURER} ${Build.MODEL}".trim())
            put("width", cfg.width and 1.inv())
            put("height", cfg.height and 1.inv())
            put("dpi", cfg.dpi)
            put("supportedRefreshRates", JSONArray(cfg.supportedRefreshRates))
            put("preferredRefreshRate", cfg.preferredRefreshRate)
            put("supportsHevc", supportsHevc)
            put("transport", cfg.transport)
            put("orientation", cfg.orientation)
            put("physicalRotationDeg", cfg.physicalRotationDeg)
            put("rotationLocked", cfg.rotationLocked)
        }
        Packet(
            type = SidePaneProtocol.TYPE_CLIENT_HELLO,
            payload = hello.toString().toByteArray(Charsets.UTF_8)
        ).writeTo(out)
    }

    private fun runWriter(out: OutputStream) {
        try {
            while (running.get() && socket?.isClosed == false) {
                val pkt = sendQueue.take()
                pkt.writeTo(out)
            }
        } catch (_: Exception) {
        }
    }

    private fun runStatsLoop() {
        try {
            while (running.get() && socket?.isClosed == false) {
                Thread.sleep(1_000L)
                val stats = JSONObject().apply {
                    put("decodedFrames", decoder.decodedFrames.get())
                    put("droppedFrames", decoder.droppedFrames.get())
                    put("avgDecodeMs", decoder.averageDecodeMs())
                    put("rttMs", lastRttMs)
                    put("transport", activeConfig.transport)
                }
                sendQueue.offer(
                    Packet(
                        type = SidePaneProtocol.TYPE_CLIENT_STATS,
                        payload = stats.toString().toByteArray(Charsets.UTF_8)
                    )
                )
            }
        } catch (_: Exception) {
        }
    }

    private fun handlePacket(pkt: Packet) {
        when (pkt.type) {
            SidePaneProtocol.TYPE_SERVER_HELLO -> {
                val json = JSONObject(String(pkt.payload, Charsets.UTF_8))
                activeCodecHevc = json.optString("codec", "h264").equals("hevc", ignoreCase = true)
                activeWidth = json.optInt("width", activeConfig.width)
                activeHeight = json.optInt("height", activeConfig.height)
                val hostName = json.optString("hostName", "Mac")
                val mode = json.optString("mode", "extend")
                val hz = json.optInt("refreshRate", activeConfig.preferredRefreshRate)
                val orientMode = json.optString("orientationMode", "")
                if (orientMode.isNotEmpty()) onOrientationModeChanged(orientMode)
                onStatusUpdate("$hostName • ${activeWidth}x${activeHeight} @ ${hz}Hz • ${mode.uppercase()} • ${if (activeCodecHevc) "HEVC" else "H.264"}", true)

                surfaceProvider()?.let { surface ->
                    if (surface.isValid) {
                        decoder.configure(surface, activeWidth, activeHeight, activeCodecHevc, fps = hz)
                        requestKeyframe()
                    }
                }
            }

            SidePaneProtocol.TYPE_VIDEO_CONFIG -> {
                val isHevc = (pkt.flags.toInt() and SidePaneProtocol.FLAG_HEVC) != 0
                activeCodecHevc = isHevc
                surfaceProvider()?.let { surface ->
                    if (surface.isValid) {
                        decoder.configure(surface, activeWidth, activeHeight, isHevc, fps = activeConfig.preferredRefreshRate, csd = pkt.payload)
                    }
                }
            }

            SidePaneProtocol.TYPE_VIDEO_FRAME -> {
                val isHevc = (pkt.flags.toInt() and SidePaneProtocol.FLAG_HEVC) != 0
                val isKeyframe = (pkt.flags.toInt() and SidePaneProtocol.FLAG_KEYFRAME) != 0
                surfaceProvider()?.let { surface ->
                    if (surface.isValid) {
                        decoder.configure(surface, activeWidth, activeHeight, isHevc, fps = activeConfig.preferredRefreshRate)
                        decoder.submitFrame(pkt.payload, pkt.timestampUs, isKeyframe = isKeyframe)
                    }
                }
            }

            SidePaneProtocol.TYPE_PING -> {
                if (pkt.payload.size >= 8) {
                    val reply = ByteArray(16)
                    System.arraycopy(pkt.payload, 0, reply, 0, 8)
                    val nowUs = System.nanoTime() / 1_000L
                    for (i in 0 until 8) {
                        reply[8 + i] = ((nowUs shr (56 - i * 8)) and 0xFF).toByte()
                    }
                    sendQueue.offer(Packet(type = SidePaneProtocol.TYPE_PONG, seq = pkt.seq, payload = reply))
                }
            }

            SidePaneProtocol.TYPE_SERVER_STATUS -> {
                val json = JSONObject(String(pkt.payload, Charsets.UTF_8))
                val mode = json.optString("mode", "extend").uppercase()
                val codec = json.optString("codec", "h264").uppercase()
                val kbps = json.optInt("bitrateKbps", 0)
                val fps = json.optInt("fps", activeConfig.preferredRefreshRate)
                val throttled = json.optBoolean("staticThrottleActive", false)
                val orientMode = json.optString("orientationMode", "")
                if (orientMode.isNotEmpty()) onOrientationModeChanged(orientMode)
                val saverTag = if (throttled) " • Battery Saver" else ""
                onStatusUpdate("${activeConfig.transport.uppercase()} • $mode • ${fps}Hz • $codec • ${kbps / 1000} Mbps$saverTag", true)
            }
        }
    }

    private fun closeSocket() {
        try { socket?.close() } catch (_: Exception) {}
        socket = null
    }
}
