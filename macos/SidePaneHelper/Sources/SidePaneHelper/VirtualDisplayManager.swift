import CGVirtualDisplayBridge
import CoreGraphics
import Foundation

public struct DisplayConfig: Equatable {
    public var width: Int
    public var height: Int
    public var refreshRate: Int
    public var hiDPI: Bool
    public var dpi: Int

    public init(width: Int, height: Int, refreshRate: Int, hiDPI: Bool = false, dpi: Int = 320) {
        // Ensure even dimensions for H.264 / HEVC macroblock alignment
        self.width = max(640, width & ~1)
        self.height = max(360, height & ~1)
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
        self.dpi = max(120, dpi)
    }

    public var physicalSizeMM: CGSize {
        let inchesW = Double(width) / Double(dpi)
        let inchesH = Double(height) / Double(dpi)
        return CGSize(width: max(80.0, inchesW * 25.4), height: max(50.0, inchesH * 25.4))
    }
}

/// Manages the lifecycle of the private CGVirtualDisplay so the Android phone
/// appears natively in macOS System Settings > Displays.
public final class VirtualDisplayManager {
    private var handle: SPVirtualDisplayHandle?
    public private(set) var currentConfig: DisplayConfig?
    public var onTerminated: (() -> Void)?

    public static var isSupported: Bool {
        SPVirtualDisplayHandle.isSupportedOnCurrentMacOS()
    }

    public var displayID: CGDirectDisplayID? {
        guard let handle, handle.isActive else { return nil }
        return handle.displayID
    }

    public init() {}

    /// Creates or updates the virtual display to match the phone's resolution, aspect ratio, and refresh rates.
    public func ensureDisplay(
        name: String = "SidePane Display",
        config: DisplayConfig,
        supportedRefreshRates: [Int] = [30, 60, 90, 120]
    ) throws -> CGDirectDisplayID {
        let rates = Self.normalizedRates(preferred: config.refreshRate, supported: supportedRefreshRates)
        let modeSpecs = rates.map { rate in
            SPVirtualDisplayModeSpec(
                width: UInt(config.width),
                height: UInt(config.height),
                refreshRate: Double(rate)
            )
        }

        // If we already have a display with large enough bounds, reconfigure in place (fast portrait/landscape switch!)
        if let existing = handle, existing.isActive, let prev = currentConfig {
            let maxPrev = max(prev.width, prev.height)
            let maxNew = max(config.width, config.height)
            if maxNew <= maxPrev {
                try existing.applyModes(modeSpecs, hiDPI: config.hiDPI)
                currentConfig = config
                return existing.displayID
            }
        }

        destroyDisplay()

        // Allocate square max bounds so future portrait <-> landscape rotations happen without tearing down the display.
        let maxDim = UInt(max(config.width, config.height))
        let physical = config.physicalSizeMM

        let newHandle = try SPVirtualDisplayHandle(
            name: name,
            maxWidth: maxDim,
            maxHeight: maxDim,
            physicalWidth: physical.width,
            physicalHeight: physical.height,
            hiDPI: config.hiDPI,
            modes: modeSpecs,
            terminationHandler: { [weak self] in
                self?.onTerminated?()
            }
        )

        self.handle = newHandle
        self.currentConfig = config
        return newHandle.displayID
    }

    public func destroyDisplay() {
        handle?.invalidate()
        handle = nil
        currentConfig = nil
    }

    /// Returns deduplicated refresh rates ordered with the preferred rate first.
    public static func normalizedRates(preferred: Int, supported: [Int]) -> [Int] {
        let allowed = [30, 60, 90, 120]
        let maxSupported = supported.max() ?? 60
        var result: [Int] = []
        let clampedPreferred = min(max(30, preferred), maxSupported)
        result.append(clampedPreferred)
        for rate in allowed where rate <= maxSupported && !result.contains(rate) {
            result.append(rate)
        }
        return result
    }
}
