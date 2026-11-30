import AppKit
import Foundation

// Headless macOS SidePane streaming helper managed by PhoneBox.Agent.
// Supports:
//   --port <uint16>               TCP port to listen on (default: 7337)
//   --mode <extend|mirror>        Display mode (default: extend)
//   --position <left|right|above|below>  Virtual display edge (default: right)
//   --codec <hevc|h264>           Preferred codec (default: hevc if supported)
//   --battery-saver               Enable static-frame throttling
//   --check                       Print capability info and exit

setbuf(stdout, nil)
setbuf(stderr, nil)

let args = CommandLine.arguments

if args.contains("--check") {
    print("CGVirtualDisplay supported: \(VirtualDisplayManager.isSupported)")
    print("HEVC hardware encode supported: \(VideoEncoder.supportsHEVC())")
    print("ADB path: \(ADBManager.locateADB() ?? "not found")")
    exit(0)
}

func argValue(_ flag: String) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

let port: UInt16 = argValue("--port").flatMap(UInt16.init) ?? SidePaneConstants.defaultPort
let modeArg = (argValue("--mode") ?? "extend").lowercased()
let mode: DisplayModeKind = (modeArg == "mirror") ? .mirror : .extend

let posArg = (argValue("--position") ?? "right").lowercased()
let edge: DisplayEdge = {
    switch posArg {
    case "left": return .left
    case "above": return .above
    case "below": return .below
    default: return .right
    }
}()

let codecArg = argValue("--codec")?.lowercased()
let batterySaver = args.contains("--battery-saver")

let controller = SessionController(port: port)
controller.setMode(mode)
controller.setPlacement(DisplayPlacement(edge: edge, alignment: .center))
controller.setBatterySaver(batterySaver)
if codecArg == "h264" {
    controller.setCodec(.h264)
} else if codecArg == "hevc" && VideoEncoder.supportsHEVC() {
    controller.setCodec(.hevc)
}

controller.onSnapshotChanged = { snap in
    if let err = snap.lastError, !err.isEmpty {
        fputs("[SidePaneHelper] error: \(err)\n", stderr)
    }
}

do {
    try controller.start()
    print("[SidePaneHelper] listening on port \(port) (mode=\(mode.rawValue), edge=\(edge.rawValue), batterySaver=\(batterySaver))")
} catch {
    fputs("[SidePaneHelper] failed to start: \(error.localizedDescription)\n", stderr)
    exit(1)
}

// Handle SIGTERM / SIGINT cleanly so the virtual display and adb reverse rule are always torn down.
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)

let sigQueue = DispatchQueue(label: "net.oxog.phonebox.sidepane.signals")
let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)

let shutdown: () -> Void = {
    print("[SidePaneHelper] stopping...")
    controller.stop()
    exit(0)
}
sigInt.setEventHandler(handler: shutdown)
sigTerm.setEventHandler(handler: shutdown)
sigInt.resume()
sigTerm.resume()

dispatchMain()
