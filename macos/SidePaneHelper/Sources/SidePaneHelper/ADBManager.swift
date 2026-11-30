import Foundation

public enum ADBStatus: Equatable {
    case adbNotFound
    case noDevice
    case unauthorized(serial: String)
    case ready(serial: String, model: String)

    public var summary: String {
        switch self {
        case .adbNotFound:
            return "USB: adb not installed"
        case .noDevice:
            return "USB: No Android device detected"
        case .unauthorized(let serial):
            return "USB: Authorize debugging on \(serial)"
        case .ready(_, let model):
            return "USB: Ready (\(model))"
        }
    }
}

/// Watches for plugged-in Android devices over USB and automatically sets up
/// `adb reverse tcp:<port> tcp:<port>` so the phone connects with zero root required.
public final class ADBManager {
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.sidepane.adb", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var activeSerial: String?
    public private(set) var status: ADBStatus = .noDevice
    public var onStatusChanged: ((ADBStatus) -> Void)?

    public init(port: UInt16 = SidePaneConstants.defaultPort) {
        self.port = port
    }

    public func startMonitoring() {
        stopMonitoring()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.pollDevices()
        }
        self.timer = timer
        timer.resume()
    }

    public func stopMonitoring() {
        timer?.cancel()
        timer = nil
    }

    public static func locateADB() -> String? {
        var candidates: [String] = [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/usr/bin/adb"
        ]
        if let androidHome = ProcessInfo.processInfo.environment["ANDROID_HOME"] {
            candidates.insert("\(androidHome)/platform-tools/adb", at: 0)
        }
        if let sdkRoot = ProcessInfo.processInfo.environment["ANDROID_SDK_ROOT"] {
            candidates.insert("\(sdkRoot)/platform-tools/adb", at: 0)
        }
        let home = NSHomeDirectory()
        candidates.append("\(home)/Library/Android/sdk/platform-tools/adb")

        let fm = FileManager.default
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    private func pollDevices() {
        guard let adbPath = Self.locateADB() else {
            activeSerial = nil
            updateStatus(.adbNotFound)
            return
        }

        let output = runProcess(adbPath, args: ["devices", "-l"])
        let parsed = Self.parseDevicesOutput(output)

        if let readyDevice = parsed.first(where: { $0.state == "device" }) {
            // Re-apply adb reverse if this is a newly plugged-in device (or after unplug/replug)
            if activeSerial != readyDevice.serial {
                _ = runProcess(adbPath, args: ["-s", readyDevice.serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
                activeSerial = readyDevice.serial
            } else {
                // Keep reverse mapping alive if adbd restarted on the phone
                let revList = runProcess(adbPath, args: ["-s", readyDevice.serial, "reverse", "--list"])
                if !revList.contains("tcp:\(port)") {
                    _ = runProcess(adbPath, args: ["-s", readyDevice.serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
                }
            }
            updateStatus(.ready(serial: readyDevice.serial, model: readyDevice.model))
        } else if let unauth = parsed.first(where: { $0.state == "unauthorized" }) {
            activeSerial = nil
            updateStatus(.unauthorized(serial: unauth.serial))
        } else {
            activeSerial = nil
            updateStatus(.noDevice)
        }
    }

    private func updateStatus(_ newStatus: ADBStatus) {
        guard newStatus != status else { return }
        status = newStatus
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChanged?(newStatus)
        }
    }

    public struct ParsedDevice: Equatable {
        public let serial: String
        public let state: String
        public let model: String
    }

    public static func parseDevicesOutput(_ output: String) -> [ParsedDevice] {
        var devices: [ParsedDevice] = []
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let state = parts[1]
            let modelToken = parts.first(where: { $0.hasPrefix("model:") })
            let model = modelToken?.replacingOccurrences(of: "model:", with: "").replacingOccurrences(of: "_", with: " ") ?? serial
            devices.append(ParsedDevice(serial: serial, state: state, model: model))
        }
        return devices
    }

    private func runProcess(_ executable: String, args: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }
}
