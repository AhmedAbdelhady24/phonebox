package net.oxog.phonebox.deskpanel.sidepane

import java.io.ByteArrayOutputStream

/**
 * Patches H.264 SPS (NAL unit type 7) VUI bitstream restrictions to declare:
 *   max_num_reorder_frames = 0
 *   max_dec_frame_buffering = 1
 * so hardware decoders flush each frame immediately with minimal latency.
 */
object H264SpsPatcher {

    fun patchAnnexB(annexB: ByteArray): ByteArray {
        val nalRanges = findAnnexBNals(annexB)
        if (nalRanges.isEmpty()) return annexB

        var modified = false
        val out = ByteArrayOutputStream(annexB.size + 16)
        for ((startCodeStart, nalStart, nalEnd) in nalRanges) {
            val nalLen = nalEnd - nalStart
            if (nalLen > 4 && (annexB[nalStart].toInt() and 0x1F) == 7) {
                val origNal = annexB.copyOfRange(nalStart, nalEnd)
                val patched = patchSpsNal(origNal)
                out.write(annexB, startCodeStart, nalStart - startCodeStart)
                out.write(patched)
                if (!patched.contentEquals(origNal)) modified = true
            } else {
                out.write(annexB, startCodeStart, nalEnd - startCodeStart)
            }
        }
        return if (modified) out.toByteArray() else annexB
    }

    private data class NalRange(val startCodeStart: Int, val nalStart: Int, val nalEnd: Int)

    private fun findAnnexBNals(data: ByteArray): List<NalRange> {
        val starts = ArrayList<Pair<Int, Int>>()
        var i = 0
        while (i + 3 < data.size) {
            if (data[i] == 0.toByte() && data[i + 1] == 0.toByte()) {
                if (data[i + 2] == 1.toByte()) {
                    starts.add(i to (i + 3))
                    i += 3
                    continue
                } else if (i + 3 < data.size && data[i + 2] == 0.toByte() && data[i + 3] == 1.toByte()) {
                    starts.add(i to (i + 4))
                    i += 4
                    continue
                }
            }
            i++
        }
        if (starts.isEmpty()) return emptyList()
        val result = ArrayList<NalRange>(starts.size)
        for (idx in starts.indices) {
            val (scStart, nalStart) = starts[idx]
            val nalEnd = if (idx + 1 < starts.size) starts[idx + 1].first else data.size
            result.add(NalRange(scStart, nalStart, nalEnd))
        }
        return result
    }

    fun patchSpsNal(nal: ByteArray): ByteArray {
        return try {
            val rbsp = removeEmulationPrevention(nal)
            val r = BitReader(rbsp)
            val w = BitWriter()

            w.writeBits(r.readBits(8), 8)
            val profileIdc = r.readBits(8)
            w.writeBits(profileIdc, 8)
            w.writeBits(r.readBits(8), 8)
            w.writeBits(r.readBits(8), 8)
            w.writeUE(r.readUE())

            if (profileIdc in intArrayOf(100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135)) {
                val chromaFormatIdc = r.readUE()
                w.writeUE(chromaFormatIdc)
                if (chromaFormatIdc == 3) w.writeBit(r.readBit())
                w.writeUE(r.readUE())
                w.writeUE(r.readUE())
                w.writeBit(r.readBit())
                val seqScalingPresent = r.readBit()
                w.writeBit(seqScalingPresent)
                if (seqScalingPresent == 1) {
                    val count = if (chromaFormatIdc != 3) 8 else 12
                    for (idx in 0 until count) {
                        val listPresent = r.readBit()
                        w.writeBit(listPresent)
                        if (listPresent == 1) copyScalingList(r, w, if (idx < 6) 16 else 64)
                    }
                }
            }

            w.writeUE(r.readUE())
            val picOrderCntType = r.readUE()
            w.writeUE(picOrderCntType)
            when (picOrderCntType) {
                0 -> w.writeUE(r.readUE())
                1 -> {
                    w.writeBit(r.readBit())
                    w.writeSE(r.readSE())
                    w.writeSE(r.readSE())
                    val numRef = r.readUE()
                    w.writeUE(numRef)
                    for (k in 0 until numRef) w.writeSE(r.readSE())
                }
            }

            val maxNumRefFrames = r.readUE()
            w.writeUE(maxNumRefFrames)
            w.writeBit(r.readBit())
            w.writeUE(r.readUE())
            w.writeUE(r.readUE())
            val frameMbsOnly = r.readBit()
            w.writeBit(frameMbsOnly)
            if (frameMbsOnly == 0) w.writeBit(r.readBit())
            w.writeBit(r.readBit())
            val frameCropping = r.readBit()
            w.writeBit(frameCropping)
            if (frameCropping == 1) {
                w.writeUE(r.readUE())
                w.writeUE(r.readUE())
                w.writeUE(r.readUE())
                w.writeUE(r.readUE())
            }

            val vuiPresent = r.readBit()
            w.writeBit(1)
            if (vuiPresent == 1) {
                copyVuiAndPatchRestrictions(r, w, maxNumRefFrames.coerceAtLeast(1))
            } else {
                w.writeBit(0)
                w.writeBit(0)
                w.writeBit(0)
                w.writeBit(0)
                w.writeBit(0)
                w.writeBit(0)
                w.writeBit(0)
                w.writeBit(0)
                writeLowLatencyBitstreamRestrictions(w, maxNumRefFrames.coerceAtLeast(1))
            }

            w.writeBit(1)
            w.alignToByte()
            addEmulationPrevention(w.toByteArray())
        } catch (_: Exception) {
            nal
        }
    }

    private fun copyVuiAndPatchRestrictions(r: BitReader, w: BitWriter, maxDecBuffering: Int) {
        val aspectRatio = r.readBit()
        w.writeBit(aspectRatio)
        if (aspectRatio == 1) {
            val idc = r.readBits(8)
            w.writeBits(idc, 8)
            if (idc == 255) {
                w.writeBits(r.readBits(16), 16)
                w.writeBits(r.readBits(16), 16)
            }
        }
        val overscan = r.readBit()
        w.writeBit(overscan)
        if (overscan == 1) w.writeBit(r.readBit())

        val videoSignal = r.readBit()
        w.writeBit(videoSignal)
        if (videoSignal == 1) {
            w.writeBits(r.readBits(3), 3)
            w.writeBit(r.readBit())
            val colourDesc = r.readBit()
            w.writeBit(colourDesc)
            if (colourDesc == 1) {
                w.writeBits(r.readBits(8), 8)
                w.writeBits(r.readBits(8), 8)
                w.writeBits(r.readBits(8), 8)
            }
        }

        val chromaLoc = r.readBit()
        w.writeBit(chromaLoc)
        if (chromaLoc == 1) {
            w.writeUE(r.readUE())
            w.writeUE(r.readUE())
        }

        val timingInfo = r.readBit()
        w.writeBit(timingInfo)
        if (timingInfo == 1) {
            w.writeBits(r.readBits(16), 16)
            w.writeBits(r.readBits(16), 16)
            w.writeBits(r.readBits(16), 16)
            w.writeBits(r.readBits(16), 16)
            w.writeBit(r.readBit())
        }

        val nalHrd = r.readBit()
        w.writeBit(nalHrd)
        if (nalHrd == 1) copyHrd(r, w)

        val vclHrd = r.readBit()
        w.writeBit(vclHrd)
        if (vclHrd == 1) copyHrd(r, w)

        if (nalHrd == 1 || vclHrd == 1) w.writeBit(r.readBit())
        w.writeBit(r.readBit())

        val existingRestrictions = r.readBit()
        if (existingRestrictions == 1) {
            r.readBit()
            r.readUE()
            r.readUE()
            r.readUE()
            r.readUE()
            r.readUE()
            r.readUE()
        }
        writeLowLatencyBitstreamRestrictions(w, maxDecBuffering)
    }

    private fun writeLowLatencyBitstreamRestrictions(w: BitWriter, maxDecBuffering: Int) {
        w.writeBit(1)
        w.writeBit(1)
        w.writeUE(0)
        w.writeUE(0)
        w.writeUE(11)
        w.writeUE(11)
        w.writeUE(0)
        w.writeUE(maxDecBuffering)
    }

    private fun copyHrd(r: BitReader, w: BitWriter) {
        val cpbCntMinus1 = r.readUE()
        w.writeUE(cpbCntMinus1)
        w.writeBits(r.readBits(4), 4)
        w.writeBits(r.readBits(4), 4)
        for (i in 0..cpbCntMinus1) {
            w.writeUE(r.readUE())
            w.writeUE(r.readUE())
            w.writeBit(r.readBit())
        }
        w.writeBits(r.readBits(5), 5)
        w.writeBits(r.readBits(5), 5)
        w.writeBits(r.readBits(5), 5)
        w.writeBits(r.readBits(5), 5)
    }

    private fun copyScalingList(r: BitReader, w: BitWriter, size: Int) {
        var lastScale = 8
        var nextScale = 8
        for (j in 0 until size) {
            if (nextScale != 0) {
                val delta = r.readSE()
                w.writeSE(delta)
                nextScale = (lastScale + delta + 256) % 256
            }
            lastScale = if (nextScale == 0) lastScale else nextScale
        }
    }

    private fun removeEmulationPrevention(nal: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(nal.size)
        var zeros = 0
        for (b in nal) {
            val v = b.toInt() and 0xFF
            if (zeros == 2 && v == 0x03) {
                zeros = 0
                continue
            }
            out.write(v)
            zeros = if (v == 0) zeros + 1 else 0
        }
        return out.toByteArray()
    }

    private fun addEmulationPrevention(rbsp: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(rbsp.size + 4)
        var zeros = 0
        for (b in rbsp) {
            val v = b.toInt() and 0xFF
            if (zeros == 2 && v <= 0x03) {
                out.write(0x03)
                zeros = 0
            }
            out.write(v)
            zeros = if (v == 0) zeros + 1 else 0
        }
        return out.toByteArray()
    }

    private class BitReader(private val data: ByteArray) {
        private var bitPos = 0

        fun readBit(): Int {
            val byteIdx = bitPos ushr 3
            if (byteIdx >= data.size) throw IndexOutOfBoundsException()
            val bitIdx = 7 - (bitPos and 7)
            bitPos++
            return (data[byteIdx].toInt() ushr bitIdx) and 1
        }

        fun readBits(count: Int): Int {
            var v = 0
            for (i in 0 until count) v = (v shl 1) or readBit()
            return v
        }

        fun readUE(): Int {
            var zeros = 0
            while (readBit() == 0) {
                zeros++
                if (zeros > 31) throw IllegalStateException("Invalid UE")
            }
            return if (zeros == 0) 0 else ((1 shl zeros) - 1 + readBits(zeros))
        }

        fun readSE(): Int {
            val codeNum = readUE()
            val sign = if ((codeNum and 1) == 1) 1 else -1
            return sign * ((codeNum + 1) ushr 1)
        }
    }

    private class BitWriter {
        private val out = ByteArrayOutputStream()
        private var curByte = 0
        private var bitCount = 0

        fun writeBit(bit: Int) {
            curByte = (curByte shl 1) or (bit and 1)
            bitCount++
            if (bitCount == 8) {
                out.write(curByte)
                curByte = 0
                bitCount = 0
            }
        }

        fun writeBits(value: Int, count: Int) {
            for (i in (count - 1) downTo 0) writeBit((value ushr i) and 1)
        }

        fun writeUE(value: Int) {
            val v = value + 1
            val bits = 32 - Integer.numberOfLeadingZeros(v)
            for (i in 0 until (bits - 1)) writeBit(0)
            writeBits(v, bits)
        }

        fun writeSE(value: Int) {
            val codeNum = if (value <= 0) (-2 * value) else (2 * value - 1)
            writeUE(codeNum)
        }

        fun alignToByte() {
            if (bitCount > 0) {
                curByte = curByte shl (8 - bitCount)
                out.write(curByte)
                curByte = 0
                bitCount = 0
            }
        }

        fun toByteArray(): ByteArray = out.toByteArray()
    }
}
