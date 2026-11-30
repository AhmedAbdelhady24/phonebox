package net.oxog.phonebox.deskpanel.sidepane

import java.io.DataInputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

object SidePaneProtocol {
    val MAGIC = byteArrayOf(0x53, 0x50, 0x4E, 0x31) // "SPN1"
    const val HEADER_SIZE = 24
    const val DEFAULT_PORT = 7337
    const val MAX_PAYLOAD_SIZE = 16 * 1024 * 1024

    const val TYPE_CLIENT_HELLO: Byte = 0x01
    const val TYPE_SERVER_HELLO: Byte = 0x02
    const val TYPE_VIDEO_CONFIG: Byte = 0x03
    const val TYPE_VIDEO_FRAME: Byte = 0x04
    const val TYPE_TOUCH_INPUT: Byte = 0x05
    const val TYPE_DISPLAY_UPDATE: Byte = 0x06
    const val TYPE_PING: Byte = 0x07
    const val TYPE_PONG: Byte = 0x08
    const val TYPE_CLIENT_STATS: Byte = 0x09
    const val TYPE_KEYFRAME_REQUEST: Byte = 0x0A
    const val TYPE_SERVER_STATUS: Byte = 0x0B

    const val FLAG_HEVC: Int = 1 shl 0
    const val FLAG_KEYFRAME: Int = 1 shl 1

    const val TOUCH_MOVE: Byte = 0
    const val TOUCH_LEFT_DOWN: Byte = 1
    const val TOUCH_LEFT_UP: Byte = 2
    const val TOUCH_LEFT_DRAG: Byte = 3
    const val TOUCH_RIGHT_CLICK: Byte = 4
    const val TOUCH_SCROLL: Byte = 5
}

data class Packet(
    val type: Byte,
    val flags: Byte = 0,
    val seq: Int = 0,
    val timestampUs: Long = System.nanoTime() / 1_000L,
    val payload: ByteArray = ByteArray(0)
) {
    fun writeTo(out: OutputStream) {
        val header = ByteBuffer.allocate(SidePaneProtocol.HEADER_SIZE)
            .order(ByteOrder.BIG_ENDIAN)
        header.put(SidePaneProtocol.MAGIC)
        header.put(type)
        header.put(flags)
        header.putShort(0)
        header.putInt(seq)
        header.putLong(timestampUs)
        header.putInt(payload.size)
        out.write(header.array())
        if (payload.isNotEmpty()) {
            out.write(payload)
        }
        out.flush()
    }

    companion object {
        fun readFrom(input: DataInputStream): Packet {
            val headerBytes = ByteArray(SidePaneProtocol.HEADER_SIZE)
            input.readFully(headerBytes)
            val buf = ByteBuffer.wrap(headerBytes).order(ByteOrder.BIG_ENDIAN)

            for (i in 0 until 4) {
                if (buf.get() != SidePaneProtocol.MAGIC[i]) {
                    throw IllegalStateException("Invalid SidePane packet magic")
                }
            }
            val type = buf.get()
            val flags = buf.get()
            buf.short // reserved
            val seq = buf.int
            val timestampUs = buf.long
            val payloadLen = buf.int

            if (payloadLen < 0 || payloadLen > SidePaneProtocol.MAX_PAYLOAD_SIZE) {
                throw IllegalStateException("Invalid SidePane payload length: $payloadLen")
            }

            val payload = ByteArray(payloadLen)
            if (payloadLen > 0) {
                input.readFully(payload)
            }
            return Packet(type, flags, seq, timestampUs, payload)
        }
    }
}

data class TouchPayload(
    val action: Byte,
    val pointerCount: Byte = 1,
    val x: Float,
    val y: Float,
    val scrollDx: Float = 0f,
    val scrollDy: Float = 0f
) {
    fun toBytes(): ByteArray {
        val buf = ByteBuffer.allocate(20).order(ByteOrder.BIG_ENDIAN)
        buf.put(action)
        buf.put(pointerCount)
        buf.putShort(0)
        buf.putFloat(x.coerceIn(0f, 1f))
        buf.putFloat(y.coerceIn(0f, 1f))
        buf.putFloat(scrollDx)
        buf.putFloat(scrollDy)
        return buf.array()
    }
}
