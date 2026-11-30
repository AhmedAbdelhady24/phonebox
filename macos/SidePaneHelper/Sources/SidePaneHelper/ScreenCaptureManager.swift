import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Decides whether to emit or skip a static frame when Battery Saver Mode is enabled.
public struct BatterySaverFilter {
    public var enabled: Bool
    private var consecutiveIdleFrames: Int = 0
    private var lastEmittedTimeSec: Double = 0
    public private(set) var isThrottling: Bool = false

    public init(enabled: Bool = false) {
        self.enabled = enabled
    }

    public mutating func shouldEmitFrame(hasDirtyRects: Bool, nowSec: Double) -> Bool {
        guard enabled else {
            consecutiveIdleFrames = 0
            isThrottling = false
            lastEmittedTimeSec = nowSec
            return true
        }

        if hasDirtyRects {
            consecutiveIdleFrames = 0
            isThrottling = false
            lastEmittedTimeSec = nowSec
            return true
        }

        consecutiveIdleFrames += 1
        // After ~0.5s of static screen, drop to ~5 fps (200 ms interval) to save phone battery & Wi-Fi airtime.
        if consecutiveIdleFrames > 15 {
            isThrottling = true
            if nowSec - lastEmittedTimeSec >= 0.20 {
                lastEmittedTimeSec = nowSec
                return true
            }
            return false
        }

        lastEmittedTimeSec = nowSec
        return true
    }
}

/// Captures either the SidePane virtual display (Extend mode) or main display (Mirror mode)
/// via ScreenCaptureKit with hardware NV12 output for zero-copy VideoToolbox encoding.
public final class ScreenCaptureManager: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "com.sidepane.capture", qos: .userInteractive)
    private var batterySaver = BatterySaverFilter(enabled: false)

    public var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    public var onStaticThrottleChanged: ((Bool) -> Void)?
    public var onError: ((Error) -> Void)?

    public func setBatterySaver(enabled: Bool) {
        sampleQueue.async { [weak self] in
            self?.batterySaver.enabled = enabled
        }
    }

    public func startCapture(
        displayID: CGDirectDisplayID,
        width: Int,
        height: Int,
        fps: Int
    ) async throws {
        await stopCapture()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(
                domain: "com.sidepane.capture",
                code: 2001,
                userInfo: [NSLocalizedDescriptionKey: "Display \(displayID) was not found in ScreenCaptureKit. Ensure Screen Recording permission is granted."]
            )
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 2
        config.showsCursor = true
        config.capturesAudio = false
        config.scalesToFit = true

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await newStream.startCapture()
        self.stream = newStream
    }

    public func stopCapture() async {
        guard let active = stream else { return }
        stream = nil
        try? await active.stopCapture()
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        // Inspect ScreenCaptureKit frame status & dirty rects for Battery Saver Mode
        var hasContentChange = true
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let info = attachmentsArray.first {
            if let rawStatus = info[.status] as? Int,
               let frameStatus = SCFrameStatus(rawValue: rawStatus),
               frameStatus == .idle {
                hasContentChange = false
            } else if let dirtyRects = info[.dirtyRects] as? [Any], dirtyRects.isEmpty {
                hasContentChange = false
            }
        }

        let wasThrottling = batterySaver.isThrottling
        let nowSec = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
        let emit = batterySaver.shouldEmitFrame(hasDirtyRects: hasContentChange, nowSec: nowSec)
        if batterySaver.isThrottling != wasThrottling {
            onStaticThrottleChanged?(batterySaver.isThrottling)
        }

        guard emit else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onFrame?(pixelBuffer, pts)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }
}
