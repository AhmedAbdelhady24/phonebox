import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public struct EncodedFrame {
    public let data: Data
    public let isKeyframe: Bool
    public let codec: CodecKind
    public let timestampUs: UInt64
    public let parameterSets: Data?
}

/// Pure adaptive bitrate controller (exposed for unit testing).
public struct AdaptiveBitrateController {
    public private(set) var currentBitrateKbps: Int
    public let minBitrateKbps: Int
    public let maxBitrateKbps: Int

    public init(transport: TransportKind, width: Int, height: Int, fps: Int) {
        let pixelsPerSec = Double(width * height * max(fps, 30))
        // Keep USB bitrate within USB 2.0 adb-reverse sweet spot (8–16 Mbps) to prevent TCP queuing latency
        let targetKbps = Int((pixelsPerSec * (transport == .usb ? 0.075 : 0.055)) / 1000.0)
        if transport == .usb {
            self.minBitrateKbps = 4_000
            self.maxBitrateKbps = 16_000
            self.currentBitrateKbps = min(max(targetKbps, 8_000), 12_000)
        } else {
            self.minBitrateKbps = 2_000
            self.maxBitrateKbps = 14_000
            self.currentBitrateKbps = min(max(targetKbps, 4_000), 10_000)
        }
    }

    /// Adjusts bitrate based on observed client RTT (ms) and dropped frame count.
    public mutating func update(rttMs: Double, droppedDelta: Int, transport: TransportKind) -> Int {
        // USB has abundant bandwidth; only back off if decoder is actively dropping frames.
        if transport == .usb {
            if droppedDelta >= 3 {
                currentBitrateKbps = max(minBitrateKbps, Int(Double(currentBitrateKbps) * 0.85))
            } else if droppedDelta == 0 && rttMs < 20.0 {
                currentBitrateKbps = min(maxBitrateKbps, currentBitrateKbps + 1_000)
            }
            return currentBitrateKbps
        }

        // Wi-Fi adaptive bitrate: react quickly to congestion (high RTT or drops), recover smoothly.
        if droppedDelta > 0 || rttMs > 45.0 {
            let factor = (droppedDelta >= 3 || rttMs > 80.0) ? 0.72 : 0.85
            currentBitrateKbps = max(minBitrateKbps, Int(Double(currentBitrateKbps) * factor))
        } else if rttMs < 25.0 {
            currentBitrateKbps = min(maxBitrateKbps, Int(Double(currentBitrateKbps) * 1.10) + 250)
        }
        return currentBitrateKbps
    }
}

/// Hardware-accelerated low-latency H.264 / HEVC encoder using VideoToolbox.
public final class VideoEncoder {
    private var session: VTCompressionSession?
    private let queue = DispatchQueue(label: "com.sidepane.encoder", qos: .userInteractive)
    private var forceNextKeyframe = true
    private var lastParameterSets: Data?
    public private(set) var activeCodec: CodecKind = .h264
    public private(set) var currentBitrateKbps: Int = 12_000

    public var onEncodedFrame: ((EncodedFrame) -> Void)?

    public init() {}

    public static func supportsHEVC() -> Bool {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 1280,
            height: 720,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        if let s = session {
            VTCompressionSessionInvalidate(s)
        }
        return status == noErr
    }

    public func configure(
        width: Int,
        height: Int,
        fps: Int,
        codec: CodecKind,
        bitrateKbps: Int
    ) throws {
        try queue.sync {
            teardownLocked()

            let useCodec: CodecKind = (codec == .hevc && Self.supportsHEVC()) ? .hevc : .h264
            self.activeCodec = useCodec
            self.currentBitrateKbps = bitrateKbps
            self.forceNextKeyframe = true
            self.lastParameterSets = nil

            let cmCodec: CMVideoCodecType = (useCodec == .hevc)
                ? kCMVideoCodecType_HEVC
                : kCMVideoCodecType_H264

            let encoderSpec: CFDictionary = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
            ] as CFDictionary

            let callback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
                guard status == noErr, let refcon, let sampleBuffer else { return }
                let encoder = Unmanaged<VideoEncoder>.fromOpaque(refcon).takeUnretainedValue()
                encoder.handleEncodedSampleBuffer(sampleBuffer)
            }

            var newSession: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width),
                height: Int32(height),
                codecType: cmCodec,
                encoderSpecification: encoderSpec,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: callback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &newSession
            )

            guard status == noErr, let session = newSession else {
                throw NSError(
                    domain: "com.sidepane.encoder",
                    code: Int(status),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to create VTCompressionSession (OSStatus \(status))"]
                )
            }

            // Ultra-low-latency real-time tuning: no B-frames, single-frame delay, speed-over-quality, Baseline H.264 for zero DPB delay on Qualcomm
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
            // Longer GOP (5s) avoids frequent large IDR spikes over lossless TCP USB
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 5) as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 5.0 as CFNumber)
            if #available(macOS 14.0, *) {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
            }

            if useCodec == .hevc {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
            } else {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
            }

            applyBitrateLocked(session: session, bitrateKbps: bitrateKbps)
            VTCompressionSessionPrepareToEncodeFrames(session)
            self.session = session
        }
    }

    public func updateBitrate(kbps: Int) {
        queue.async { [weak self] in
            guard let self, let session = self.session else { return }
            self.currentBitrateKbps = kbps
            self.applyBitrateLocked(session: session, bitrateKbps: kbps)
        }
    }

    public func requestKeyframe() {
        queue.async { [weak self] in
            self?.forceNextKeyframe = true
        }
    }

    public func encode(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        queue.async { [weak self] in
            guard let self, let session = self.session else { return }
            var frameProps: CFDictionary?
            if self.forceNextKeyframe {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
                self.forceNextKeyframe = false
            }
            VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: presentationTime,
                duration: .invalid,
                frameProperties: frameProps,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil
            )
        }
    }

    public func stop() {
        queue.sync {
            teardownLocked()
        }
    }

    private func teardownLocked() {
        if let session {
            VTCompressionSessionInvalidate(session)
            self.session = nil
        }
    }

    private func applyBitrateLocked(session: VTCompressionSession, bitrateKbps: Int) {
        let bitsPerSec = max(500_000, bitrateKbps * 1_000)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitsPerSec as CFNumber)
        // Tight data-rate cap (1.25x average over 1s) keeps Wi-Fi queues short
        let bytesPerSec = (bitsPerSec / 8) * 5 / 4
        let limits: [NSNumber] = [NSNumber(value: bytesPerSec), NSNumber(value: 1.0)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyframe = !notSync

        var paramData: Data?
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let extracted = extractParameterSets(formatDesc: formatDesc, codec: activeCodec)
            if !extracted.isEmpty {
                lastParameterSets = extracted
                paramData = extracted
            }
        }

        // Convert AVCC/HVCC 4-byte length-prefixed NALUs into Annex-B start-code NALUs for Android MediaCodec
        var totalLength = 0
        var rawPointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &rawPointer
        ) == kCMBlockBufferNoErr, let basePtr = rawPointer else {
            return
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var annexB = Data(capacity: totalLength + 64)
        if isKeyframe, let csd = paramData ?? lastParameterSets {
            annexB.append(csd)
        }

        var offset = 0
        while offset + 4 <= totalLength {
            var naluLenBE: UInt32 = 0
            memcpy(&naluLenBE, basePtr.advanced(by: offset), 4)
            let naluLen = Int(UInt32(bigEndian: naluLenBE))
            offset += 4
            guard naluLen > 0, offset + naluLen <= totalLength else { break }
            annexB.append(contentsOf: startCode)
            annexB.append(UnsafeBufferPointer(start: UnsafeRawPointer(basePtr.advanced(by: offset)).assumingMemoryBound(to: UInt8.self), count: naluLen))
            offset += naluLen
        }

        guard !annexB.isEmpty else { return }

        let frame = EncodedFrame(
            data: annexB,
            isKeyframe: isKeyframe,
            codec: activeCodec,
            timestampUs: Packet.nowMicros(),
            parameterSets: paramData
        )
        onEncodedFrame?(frame)
    }

    private func extractParameterSets(formatDesc: CMFormatDescription, codec: CodecKind) -> Data {
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var result = Data()

        if codec == .hevc {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let ptr, size > 0 {
                    result.append(contentsOf: startCode)
                    result.append(ptr, count: size)
                }
            }
        } else {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let ptr, size > 0 {
                    result.append(contentsOf: startCode)
                    result.append(ptr, count: size)
                }
            }
        }
        return result
    }
}
