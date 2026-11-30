import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct PermissionStatus {
    public let screenRecording: Bool
    public let accessibility: Bool

    public var allGranted: Bool {
        screenRecording && accessibility
    }
}

public enum PermissionsManager {
    public static func currentStatus() -> PermissionStatus {
        PermissionStatus(
            screenRecording: CGPreflightScreenCaptureAccess(),
            accessibility: AXIsProcessTrusted()
        )
    }

    @discardableResult
    public static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    @discardableResult
    public static func requestAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func openDisplaysSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func troubleshootingHints(
        permissions: PermissionStatus,
        adbStatus: ADBStatus,
        isClientConnected: Bool
    ) -> [String] {
        var hints: [String] = []
        if !permissions.screenRecording {
            hints.append("Grant Screen Recording permission in System Settings > Privacy & Security > Screen Recording, then relaunch SidePane.")
        }
        if !permissions.accessibility {
            hints.append("Grant Accessibility permission in System Settings > Privacy & Security > Accessibility to enable touch-to-pointer control.")
        }
        switch adbStatus {
        case .adbNotFound:
            hints.append("USB auto-connect needs adb: install via `brew install --cask android-platform-tools` (or connect over Wi-Fi).")
        case .unauthorized:
            hints.append("Tap 'Allow USB debugging' on your Android phone screen to authorize the USB link.")
        case .noDevice:
            if !isClientConnected {
                hints.append("Plug in your Android phone with USB Debugging enabled, or ensure both Mac and phone are on the same Wi-Fi network.")
            }
        case .ready:
            if !isClientConnected {
                hints.append("USB tunnel is ready (adb reverse active). Open the SidePane app on your Android phone to start streaming.")
            }
        }
        if hints.isEmpty {
            hints.append("All systems look healthy. If the virtual display is misplaced, open System Settings > Displays to drag its position.")
        }
        return hints
    }
}
