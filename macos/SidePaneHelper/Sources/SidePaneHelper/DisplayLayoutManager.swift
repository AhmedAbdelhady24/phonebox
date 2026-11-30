import AppKit
import CoreGraphics
import Foundation

public struct ActiveDisplayInfo: Identifiable, Equatable {
    public let id: CGDirectDisplayID
    public let name: String
    public let bounds: CGRect
    public let isMain: Bool
    public let isSidePane: Bool

    public init(id: CGDirectDisplayID, name: String, bounds: CGRect, isMain: Bool, isSidePane: Bool) {
        self.id = id
        self.name = name
        self.bounds = bounds
        self.isMain = isMain
        self.isSidePane = isSidePane
    }
}

/// Manages macOS display arrangement via public CoreGraphics display-configuration APIs
/// and stays in sync with changes made in System Settings > Displays.
public final class DisplayLayoutManager {
    public var onSystemDisplayReconfigured: (() -> Void)?
    private var isRegistered = false

    public init() {}

    deinit {
        stopObservingSystemChanges()
    }

    public func startObservingSystemChanges() {
        guard !isRegistered else { return }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(Self.reconfigCallback, userInfo)
        isRegistered = true
    }

    public func stopObservingSystemChanges() {
        guard isRegistered else { return }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(Self.reconfigCallback, userInfo)
        isRegistered = false
    }

    private static let reconfigCallback: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        guard let userInfo else { return }
        // Only notify once reconfiguration finishes (not on beginConfigurationFlag)
        if !flags.contains(.beginConfigurationFlag) {
            let manager = Unmanaged<DisplayLayoutManager>.fromOpaque(userInfo).takeUnretainedValue()
            DispatchQueue.main.async {
                manager.onSystemDisplayReconfigured?()
            }
        }
    }

    /// Enumerates all active online macOS displays (built-in, external monitors, and SidePane virtual display).
    public static func activeDisplays(sidePaneDisplayID: CGDirectDisplayID?) -> [ActiveDisplayInfo] {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else { return [] }

        var ids = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &ids, &displayCount)

        let mainID = CGMainDisplayID()
        let screenNames = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return (CGDirectDisplayID(num.uint32Value), screen.localizedName)
        })

        return ids.prefix(Int(displayCount)).map { id in
            let isSP = (id == sidePaneDisplayID)
            let fallbackName = (id == mainID) ? "Built-in Display" : "External Display \(id)"
            return ActiveDisplayInfo(
                id: id,
                name: isSP ? "SidePane" : (screenNames[id] ?? fallbackName),
                bounds: CGDisplayBounds(id),
                isMain: id == mainID,
                isSidePane: isSP
            )
        }
    }

    /// Pure geometry helper: computes the exact Quartz origin for placing `phoneSize`
    /// relative to `anchorBounds` along `edge` and `alignment`.
    public static func computeOrigin(
        anchorBounds: CGRect,
        phoneSize: CGSize,
        edge: DisplayEdge,
        alignment: DisplayAlignment
    ) -> CGPoint {
        let x: CGFloat
        let y: CGFloat

        switch edge {
        case .left:
            x = anchorBounds.minX - phoneSize.width
            y = alignedCoord(anchorStart: anchorBounds.minY, anchorSpan: anchorBounds.height, childSpan: phoneSize.height, alignment: alignment)
        case .right:
            x = anchorBounds.maxX
            y = alignedCoord(anchorStart: anchorBounds.minY, anchorSpan: anchorBounds.height, childSpan: phoneSize.height, alignment: alignment)
        case .above:
            x = alignedCoord(anchorStart: anchorBounds.minX, anchorSpan: anchorBounds.width, childSpan: phoneSize.width, alignment: alignment)
            y = anchorBounds.minY - phoneSize.height
        case .below:
            x = alignedCoord(anchorStart: anchorBounds.minX, anchorSpan: anchorBounds.width, childSpan: phoneSize.width, alignment: alignment)
            y = anchorBounds.maxY
        }

        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    private static func alignedCoord(anchorStart: CGFloat, anchorSpan: CGFloat, childSpan: CGFloat, alignment: DisplayAlignment) -> CGFloat {
        switch alignment {
        case .start:
            return anchorStart
        case .center:
            return anchorStart + (anchorSpan - childSpan) / 2.0
        case .end:
            return anchorStart + anchorSpan - childSpan
        }
    }

    /// Infers the closest (edge, alignment, anchorDisplayID) when the user rearranges the display
    /// in System Settings > Displays or drags it in the visual preview.
    public static func inferPlacement(
        phoneBounds: CGRect,
        otherDisplays: [ActiveDisplayInfo]
    ) -> DisplayPlacement? {
        guard !otherDisplays.isEmpty else { return nil }

        // Pick the nearest non-SidePane display as the anchor
        let phoneCenter = CGPoint(x: phoneBounds.midX, y: phoneBounds.midY)
        guard let anchor = otherDisplays.min(by: { a, b in
            hypot(a.bounds.midX - phoneCenter.x, a.bounds.midY - phoneCenter.y)
                < hypot(b.bounds.midX - phoneCenter.x, b.bounds.midY - phoneCenter.y)
        }) else { return nil }

        let dx = phoneCenter.x - anchor.bounds.midX
        let dy = phoneCenter.y - anchor.bounds.midY
        let normDx = dx / max(1, (anchor.bounds.width + phoneBounds.width) / 2.0)
        let normDy = dy / max(1, (anchor.bounds.height + phoneBounds.height) / 2.0)

        let edge: DisplayEdge
        if abs(normDx) >= abs(normDy) {
            edge = normDx < 0 ? .left : .right
        } else {
            edge = normDy < 0 ? .above : .below
        }

        let alignment: DisplayAlignment
        switch edge {
        case .left, .right:
            let rel = (phoneBounds.midY - anchor.bounds.minY) / max(1, anchor.bounds.height)
            alignment = rel < 0.33 ? .start : (rel > 0.67 ? .end : .center)
        case .above, .below:
            let rel = (phoneBounds.midX - anchor.bounds.minX) / max(1, anchor.bounds.width)
            alignment = rel < 0.33 ? .start : (rel > 0.67 ? .end : .center)
        }

        return DisplayPlacement(edge: edge, alignment: alignment, anchorDisplayID: anchor.id)
    }

    /// Applies the requested placement to `sidePaneDisplayID` using CoreGraphics display configuration.
    @discardableResult
    public static func applyPlacement(
        _ placement: DisplayPlacement,
        to sidePaneDisplayID: CGDirectDisplayID
    ) -> Bool {
        let displays = activeDisplays(sidePaneDisplayID: sidePaneDisplayID)
        let nonSidePane = displays.filter { !$0.isSidePane }
        guard !nonSidePane.isEmpty else { return false }

        let anchor = nonSidePane.first(where: { $0.id == placement.anchorDisplayID })
            ?? nonSidePane.first(where: { $0.isMain })
            ?? nonSidePane[0]

        let phoneBounds = CGDisplayBounds(sidePaneDisplayID)
        guard phoneBounds.width > 0, phoneBounds.height > 0 else { return false }

        let origin = computeOrigin(
            anchorBounds: anchor.bounds,
            phoneSize: phoneBounds.size,
            edge: placement.edge,
            alignment: placement.alignment
        )

        var configRef: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configRef) == .success, let cfg = configRef else {
            return false
        }

        let err = CGConfigureDisplayOrigin(cfg, sidePaneDisplayID, Int32(origin.x), Int32(origin.y))
        if err != .success {
            CGCancelDisplayConfiguration(cfg)
            return false
        }

        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success
    }
}
