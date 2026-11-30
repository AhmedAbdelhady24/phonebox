import Foundation

public enum OrientationMode: String, Codable, CaseIterable, Identifiable {
    case followPhone = "follow_phone"
    case landscape = "landscape"
    case portrait = "portrait"
    case landscapeFlipped = "landscape_flipped"
    case portraitFlipped = "portrait_flipped"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .followPhone: return "Follow Phone (Auto)"
        case .landscape: return "Landscape"
        case .portrait: return "Portrait"
        case .landscapeFlipped: return "Landscape Flipped"
        case .portraitFlipped: return "Portrait Flipped"
        }
    }

    public var shortName: String {
        switch self {
        case .followPhone: return "Auto"
        case .landscape: return "Landscape"
        case .portrait: return "Portrait"
        case .landscapeFlipped: return "Land. 180°"
        case .portraitFlipped: return "Port. 180°"
        }
    }

    public var symbolName: String {
        switch self {
        case .followPhone: return "iphone.gen3.radiowaves.left.and.right"
        case .landscape, .landscapeFlipped: return "rectangle"
        case .portrait, .portraitFlipped: return "rectangle.portrait"
        }
    }

    public var isPortrait: Bool {
        self == .portrait || self == .portraitFlipped
    }

    /// Resolves target (width, height) from the phone's native dimensions and physical orientation.
    public func resolvedDimensions(nativeLong: Int, nativeShort: Int, phonePhysicalPortrait: Bool) -> (width: Int, height: Int) {
        let longEven = max(640, nativeLong & ~1)
        let shortEven = max(360, nativeShort & ~1)
        let wantPortrait: Bool
        switch self {
        case .followPhone:
            wantPortrait = phonePhysicalPortrait
        case .portrait, .portraitFlipped:
            wantPortrait = true
        case .landscape, .landscapeFlipped:
            wantPortrait = false
        }
        return wantPortrait ? (shortEven, longEven) : (longEven, shortEven)
    }
}

public enum DisplayEdge: String, Codable, CaseIterable, Identifiable {
    case left
    case right
    case above
    case below

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .left: return "Left"
        case .right: return "Right"
        case .above: return "Above"
        case .below: return "Below"
        }
    }

    public var symbolName: String {
        switch self {
        case .left: return "rectangle.lefthalf.inset.filled"
        case .right: return "rectangle.righthalf.inset.filled"
        case .above: return "rectangle.tophalf.inset.filled"
        case .below: return "rectangle.bottomhalf.inset.filled"
        }
    }
}

public enum DisplayAlignment: String, Codable, CaseIterable, Identifiable {
    case start
    case center
    case end

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .start: return "Start"
        case .center: return "Center"
        case .end: return "End"
        }
    }
}

public struct DisplayPlacement: Codable, Equatable {
    public var edge: DisplayEdge
    public var alignment: DisplayAlignment
    /// Anchor display index/ID (0 = primary/main display).
    public var anchorDisplayID: UInt32

    public init(edge: DisplayEdge = .right, alignment: DisplayAlignment = .center, anchorDisplayID: UInt32 = 0) {
        self.edge = edge
        self.alignment = alignment
        self.anchorDisplayID = anchorDisplayID
    }
}

public struct PhoneProfile: Codable, Equatable {
    public var deviceName: String
    public var orientationMode: OrientationMode
    public var placement: DisplayPlacement
    public var preferredRefreshRate: Int
    public var preferredCodec: CodecKind
    public var resolutionScale: Double // 1.0 = native, 0.75 = scaled

    public init(
        deviceName: String,
        orientationMode: OrientationMode = .followPhone,
        placement: DisplayPlacement = DisplayPlacement(),
        preferredRefreshRate: Int = 60,
        preferredCodec: CodecKind = .h264,
        resolutionScale: Double = 1.0
    ) {
        self.deviceName = deviceName
        self.orientationMode = orientationMode
        self.placement = placement
        self.preferredRefreshRate = preferredRefreshRate
        self.preferredCodec = preferredCodec
        self.resolutionScale = resolutionScale
    }
}

/// Persists per-phone orientation, position, refresh rate, and codec preferences in UserDefaults.
public final class DevicePreferencesStore {
    private let defaults: UserDefaults
    private let storageKey = "com.sidepane.phoneProfiles.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func allProfiles() -> [String: PhoneProfile] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: PhoneProfile].self, from: data) else {
            return [:]
        }
        return decoded
    }

    public func profile(for deviceName: String) -> PhoneProfile {
        let profiles = allProfiles()
        return profiles[deviceName] ?? PhoneProfile(deviceName: deviceName)
    }

    public func save(_ profile: PhoneProfile) {
        var profiles = allProfiles()
        profiles[profile.deviceName] = profile
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: storageKey)
        }
    }

    public func removeProfile(for deviceName: String) {
        var profiles = allProfiles()
        profiles.removeValue(forKey: deviceName)
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: storageKey)
        }
    }

    public func clearAll() {
        defaults.removeObject(forKey: storageKey)
    }
}
