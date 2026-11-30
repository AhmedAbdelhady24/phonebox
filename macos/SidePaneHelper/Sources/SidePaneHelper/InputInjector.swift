import CoreGraphics
import Foundation

/// Translates normalized phone touch events into macOS Quartz pointer and scroll events
/// targeted at the active display's global coordinate space.
public final class InputInjector {
    private var lastClickTimestamp: TimeInterval = 0
    private var clickState: Int64 = 1

    public init() {}

    /// Pure coordinate mapper exposed for unit testing.
    public static func mapNormalizedPoint(
        x: Float,
        y: Float,
        displayBounds: CGRect
    ) -> CGPoint {
        let clampedX = CGFloat(min(max(x, 0.0), 1.0))
        let clampedY = CGFloat(min(max(y, 0.0), 1.0))
        return CGPoint(
            x: displayBounds.origin.x + clampedX * displayBounds.size.width,
            y: displayBounds.origin.y + clampedY * displayBounds.size.height
        )
    }

    public func inject(_ event: TouchEventPacket, targetDisplayID: CGDirectDisplayID) {
        let bounds = CGDisplayBounds(targetDisplayID)
        guard bounds.width > 0, bounds.height > 0 else { return }

        let point = Self.mapNormalizedPoint(x: event.x, y: event.y, displayBounds: bounds)
        let source = CGEventSource(stateID: .hidSystemState)

        switch event.action {
        case .move:
            if let ev = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
                ev.post(tap: .cghidEventTap)
            }

        case .leftDown:
            let now = Date().timeIntervalSince1970
            if now - lastClickTimestamp < 0.35 {
                clickState = min(clickState + 1, 3)
            } else {
                clickState = 1
            }
            lastClickTimestamp = now

            if let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
                ev.setIntegerValueField(.mouseEventClickState, value: clickState)
                ev.post(tap: .cghidEventTap)
            }

        case .leftUp:
            if let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
                ev.setIntegerValueField(.mouseEventClickState, value: clickState)
                ev.post(tap: .cghidEventTap)
            }

        case .leftDrag:
            if let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left) {
                ev.post(tap: .cghidEventTap)
            }

        case .rightClick:
            if let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right),
               let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right) {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }

        case .scroll:
            let dy = Int32(event.scrollDy.rounded())
            let dx = Int32(event.scrollDx.rounded())
            if let scroll = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) {
                scroll.location = point
                scroll.post(tap: .cghidEventTap)
            }
        }
    }
}
