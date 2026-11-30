import CoreGraphics
import CoreMedia
import Foundation

public enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case error(String)

    public var label: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting"
        case .connected: return "Connected"
        case .error: return "Error"
        }
    }
}

public struct SessionSnapshot {
    public let connectionState: ConnectionState
    public let isConnected: Bool
    public let deviceName: String
    public let transport: TransportKind
    public let mode: DisplayModeKind
    public let codec: CodecKind
    public let width: Int
    public let height: Int
    public let resolutionScale: Double
    public let refreshRate: Int
    public let supportedRefreshRates: [Int]
    public let orientationMode: OrientationMode
    public let phoneRotationLocked: Bool
    public let placement: DisplayPlacement
    public let activeDisplays: [ActiveDisplayInfo]
    public let batterySaver: Bool
    public let staticThrottleActive: Bool
    public let bitrateKbps: Int
    public let avgLatencyMs: Double
    public let p95LatencyMs: Double
    public let droppedFrames: Int
    public let sentFrames: Int
    public let adbStatus: ADBStatus
    public let permissions: PermissionStatus
    public let rememberedProfiles: [PhoneProfile]
    public let lastError: String?
}

/// Coordinates virtual display, ScreenCaptureKit, VideoToolbox, transport, ADB, touch input,
/// debounced orientation changes, CoreGraphics display positioning, and per-phone persistence.
public final class SessionController: @unchecked Sendable {
    private let displayManager = VirtualDisplayManager()
    private let layoutManager = DisplayLayoutManager()
    private let captureManager = ScreenCaptureManager()
    private let encoder = VideoEncoder()
    private let transport: TransportServer
    private let adbManager: ADBManager
    private let inputInjector = InputInjector()
    private let prefsStore: DevicePreferencesStore

    private let stateQueue = DispatchQueue(label: "com.sidepane.session")
    private var pingTimer: DispatchSourceTimer?
    private var rotationDebounceWorkItem: DispatchWorkItem?
    private var isApplyingLayout = false
    /// Incremented on every disconnect / reconfigure so stale async Tasks (e.g. mid-rotation unplug) bail cleanly.
    private var sessionGeneration: UInt64 = 0

    public private(set) var mode: DisplayModeKind = .extend
    public private(set) var preferredCodec: CodecKind = VideoEncoder.supportsHEVC() ? .hevc : .h264
    public private(set) var batterySaverEnabled: Bool = false
    public private(set) var orientationMode: OrientationMode = .followPhone
    public private(set) var placement: DisplayPlacement = DisplayPlacement()
    public private(set) var resolutionScale: Double = 1.0

    private var activeClientHello: ClientHello?
    private var isConnectingState: Bool = false
    private var nativeLongSide: Int = 2340
    private var nativeShortSide: Int = 1080
    private var phonePhysicalPortrait: Bool = false
    private var phoneRotationLocked: Bool = false

    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var activeWidth: Int = 1920
    private var activeHeight: Int = 1080
    private var activeRefreshRate: Int = 60
    private var activeTransport: TransportKind = .usb
    private var staticThrottleActive: Bool = false
    private var bitrateController = AdaptiveBitrateController(transport: .usb, width: 1920, height: 1080, fps: 60)

    private var frameSeq: UInt32 = 0
    private var sentFrames: Int = 0
    private let fastPathLock = NSLock()
    private var _fastDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var lastClientDropped: Int = 0
    private var rttSamplesMs: [Double] = []
    private var lastError: String?

    private var fastActiveDisplayID: CGDirectDisplayID {
        fastPathLock.lock()
        defer { fastPathLock.unlock() }
        return _fastDisplayID
    }

    private func setFastActiveDisplayID(_ id: CGDirectDisplayID) {
        fastPathLock.lock()
        _fastDisplayID = id
        fastPathLock.unlock()
    }

    private func nextFrameSeq() -> UInt32 {
        fastPathLock.lock()
        frameSeq &+= 1
        sentFrames += 1
        let seq = frameSeq
        fastPathLock.unlock()
        return seq
    }

    public var onSnapshotChanged: ((SessionSnapshot) -> Void)?

    public init(port: UInt16 = SidePaneConstants.defaultPort, prefsStore: DevicePreferencesStore = DevicePreferencesStore()) {
        self.transport = TransportServer(port: port)
        self.adbManager = ADBManager(port: port)
        self.prefsStore = prefsStore
        wireCallbacks()
    }

    public func start() throws {
        try transport.start()
        adbManager.startMonitoring()
        layoutManager.startObservingSystemChanges()
        notifySnapshot()
    }

    public func stop() {
        stateQueue.sync {
            sessionGeneration &+= 1
            rotationDebounceWorkItem?.cancel()
            rotationDebounceWorkItem = nil
        }
        stopPingTimer()
        layoutManager.stopObservingSystemChanges()
        adbManager.stopMonitoring()
        transport.stop()
        encoder.stop()
        Task {
            await captureManager.stopCapture()
        }
        displayManager.destroyDisplay()
    }

    /// Triggered by the Popover primary Connect button: sets connecting state and launches USB client if adb is ready.
    public func initiateConnect() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.lastError = nil
            self.isConnectingState = true
            self.notifySnapshot()

            if case .ready(let serial, _) = self.adbManager.status,
               let adbPath = ADBManager.locateADB() {
                DispatchQueue.global(qos: .userInitiated).async {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: adbPath)
                    proc.arguments = [
                        "-s", serial, "shell", "am", "start",
                        "-n", "com.sidepane.client/.MainActivity",
                        "--es", "auto_connect", "usb",
                        "--es", "host", "127.0.0.1",
                        "--ei", "port", "\(SidePaneConstants.defaultPort)"
                    ]
                    proc.standardOutput = Pipe()
                    proc.standardError = Pipe()
                    try? proc.run()
                    proc.waitUntilExit()
                }
            }
        }
    }

    /// Triggered by the Popover Disconnect button.
    public func disconnectClient() {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.isConnectingState = false
            self.transport.disconnectActiveClient()
            self.handleClientDisconnectedLocked()
        }
    }

    public func setMode(_ newMode: DisplayModeKind) {
        stateQueue.async { [weak self] in
            guard let self, self.mode != newMode else { return }
            self.mode = newMode
            self.reconfigurePipelineLocked()
            self.notifySnapshot()
        }
    }

    public func setRefreshRate(_ hz: Int) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            let supported = self.activeClientHello?.supportedRefreshRates ?? [30, 60, 90, 120]
            let clamped = min(hz, supported.max() ?? 60)
            guard self.activeRefreshRate != clamped else { return }
            self.activeRefreshRate = clamped
            self.persistCurrentPhoneProfileLocked()
            self.reconfigurePipelineLocked()
            self.notifySnapshot()
        }
    }

    public func setResolutionScale(_ scale: Double) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            let clamped = min(max(scale, 0.5), 1.0)
            guard abs(self.resolutionScale - clamped) > 0.01 else { return }
            self.resolutionScale = clamped
            self.persistCurrentPhoneProfileLocked()
            self.applyResolvedDimensionsLocked()
            self.reconfigurePipelineLocked()
            self.notifySnapshot()
        }
    }

    public func setCodec(_ codec: CodecKind) {
        stateQueue.async { [weak self] in
            guard let self, self.preferredCodec != codec else { return }
            self.preferredCodec = codec
            self.persistCurrentPhoneProfileLocked()
            self.reconfigurePipelineLocked()
            self.notifySnapshot()
        }
    }

    public func setOrientationMode(_ newMode: OrientationMode) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.orientationMode = newMode
            self.persistCurrentPhoneProfileLocked()
            self.applyResolvedDimensionsLocked()
            self.reconfigurePipelineLocked()
            self.sendServerStatusLocked()
            self.notifySnapshot()
        }
    }

    public func setPlacement(_ newPlacement: DisplayPlacement) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.placement = newPlacement
            self.persistCurrentPhoneProfileLocked()
            if self.mode == .extend, let spID = self.displayManager.displayID {
                self.applyPlacementLocked(newPlacement, to: spID)
            }
            self.notifySnapshot()
        }
    }

    public func setBatterySaver(_ enabled: Bool) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.batterySaverEnabled = enabled
            self.captureManager.setBatterySaver(enabled: enabled)
            self.sendServerStatusLocked()
            self.notifySnapshot()
        }
    }

    public func forgetPhoneProfile(_ deviceName: String) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            self.prefsStore.removeProfile(for: deviceName)
            self.notifySnapshot()
        }
    }

    public func refreshPermissionsAndDisplays() {
        notifySnapshot()
    }

    public func currentSnapshot() -> SessionSnapshot {
        stateQueue.sync { buildSnapshotLocked() }
    }

    private func wireCallbacks() {
        adbManager.onStatusChanged = { [weak self] _ in
            self?.notifySnapshot()
        }

        layoutManager.onSystemDisplayReconfigured = { [weak self] in
            self?.stateQueue.async {
                guard let self, !self.isApplyingLayout else { return }
                // Sync any arrangement change made by the user in System Settings > Displays
                if let spID = self.displayManager.displayID {
                    let displays = DisplayLayoutManager.activeDisplays(sidePaneDisplayID: spID)
                    let others = displays.filter { !$0.isSidePane }
                    if let sp = displays.first(where: { $0.isSidePane }),
                       let inferred = DisplayLayoutManager.inferPlacement(phoneBounds: sp.bounds, otherDisplays: others) {
                        if inferred != self.placement {
                            self.placement = inferred
                            self.persistCurrentPhoneProfileLocked()
                        }
                    }
                }
                self.notifySnapshot()
            }
        }

        transport.onClientConnected = { [weak self] _ in
            self?.stateQueue.async {
                self?.lastError = nil
                self?.isConnectingState = true
                self?.notifySnapshot()
            }
        }

        transport.onClientDisconnected = { [weak self] in
            self?.stateQueue.async {
                self?.handleClientDisconnectedLocked()
            }
        }

        transport.onPacketReceived = { [weak self] packet in
            guard let self else { return }
            // Fast-path touch input directly off the transport thread — zero stateQueue wait!
            if packet.type == .touchInput {
                if let touch = TouchEventPacket.parse(from: packet.payload) {
                    let targetID = self.fastActiveDisplayID
                    self.inputInjector.inject(touch, targetDisplayID: targetID)
                }
                return
            }
            self.stateQueue.async {
                self.handlePacketLocked(packet)
            }
        }

        transport.onError = { [weak self] error in
            self?.stateQueue.async {
                self?.isConnectingState = false
                self?.lastError = error.localizedDescription
                self?.notifySnapshot()
            }
        }

        encoder.onEncodedFrame = { [weak self] frame in
            guard let self else { return }
            // Send directly from VideoToolbox callback without bouncing through stateQueue!
            var flags: PacketFlags = []
            if frame.codec == .hevc { flags.insert(.hevc) }
            if frame.isKeyframe { flags.insert(.keyframe) }

            let seq = self.nextFrameSeq()
            let pkt = Packet(
                type: .videoFrame,
                flags: flags,
                seq: seq,
                timestampUs: frame.timestampUs,
                payload: frame.data
            )
            self.transport.send(pkt)
        }

        captureManager.onFrame = { [weak self] pixelBuffer, pts in
            self?.encoder.encode(pixelBuffer: pixelBuffer, presentationTime: pts)
        }

        captureManager.onStaticThrottleChanged = { [weak self] throttling in
            self?.stateQueue.async {
                self?.staticThrottleActive = throttling
                self?.sendServerStatusLocked()
                self?.notifySnapshot()
            }
        }

        captureManager.onError = { [weak self] error in
            self?.stateQueue.async {
                self?.lastError = error.localizedDescription
                self?.notifySnapshot()
            }
        }
    }

    private func handlePacketLocked(_ packet: Packet) {
        switch packet.type {
        case .clientHello:
            guard let hello = try? JSONDecoder().decode(ClientHello.self, from: packet.payload) else { return }
            activeClientHello = hello
            isConnectingState = false
            nativeLongSide = max(hello.width, hello.height)
            nativeShortSide = min(hello.width, hello.height)
            phonePhysicalPortrait = hello.height > hello.width
            phoneRotationLocked = hello.rotationLocked ?? false
            activeTransport = hello.transport

            // Restore remembered per-phone orientation, position, refresh rate, and codec!
            let saved = prefsStore.profile(for: hello.deviceName)
            orientationMode = saved.orientationMode
            placement = saved.placement
            resolutionScale = saved.resolutionScale
            activeRefreshRate = min(saved.preferredRefreshRate, hello.supportedRefreshRates.max() ?? hello.preferredRefreshRate)
            if hello.supportsHevc {
                preferredCodec = saved.preferredCodec
            } else {
                preferredCodec = .h264
            }

            applyResolvedDimensionsLocked()
            sentFrames = 0
            lastClientDropped = 0
            rttSamplesMs.removeAll(keepingCapacity: true)
            bitrateController = AdaptiveBitrateController(
                transport: activeTransport,
                width: activeWidth,
                height: activeHeight,
                fps: activeRefreshRate
            )
            reconfigurePipelineLocked()
            startPingTimer()
            notifySnapshot()

        case .touchInput:
            if let touch = TouchEventPacket.parse(from: packet.payload) {
                inputInjector.inject(touch, targetDisplayID: activeDisplayID)
            }

        case .displayUpdate:
            guard let update = try? JSONDecoder().decode(DisplayUpdate.self, from: packet.payload) else { return }
            if let locked = update.rotationLocked {
                phoneRotationLocked = locked
            }
            if let bs = update.batterySaver {
                batterySaverEnabled = bs
                captureManager.setBatterySaver(enabled: bs)
            }
            if let hz = update.refreshRate, hz != activeRefreshRate {
                activeRefreshRate = hz
                persistCurrentPhoneProfileLocked()
            }
            if let codec = update.preferredCodec, codec != preferredCodec {
                preferredCodec = codec
                persistCurrentPhoneProfileLocked()
            }

            // Detect physical orientation change from Android sensor/config update
            var newPhysicalPortrait = phonePhysicalPortrait
            if let orient = update.orientation {
                newPhysicalPortrait = (orient == "portrait")
            } else if let deg = update.physicalRotationDeg {
                newPhysicalPortrait = (deg == 0 || deg == 180)
            } else if let w = update.width, let h = update.height {
                newPhysicalPortrait = h > w
            }

            if let w = update.width, let h = update.height {
                nativeLongSide = max(w, h)
                nativeShortSide = min(w, h)
            }

            if newPhysicalPortrait != phonePhysicalPortrait {
                phonePhysicalPortrait = newPhysicalPortrait
                if orientationMode == .followPhone {
                    // Debounce physical rotation by 300ms to prevent flicker & handle mid-rotation unplug safely
                    scheduleDebouncedRotationLocked()
                } else {
                    notifySnapshot()
                }
            } else {
                applyResolvedDimensionsLocked()
                reconfigurePipelineLocked()
                notifySnapshot()
            }

        case .ping:
            guard packet.payload.count >= 8 else { return }
            var pongPayload = Data(packet.payload.prefix(8))
            var nowBE = Packet.nowMicros().bigEndian
            withUnsafeBytes(of: &nowBE) { pongPayload.append(contentsOf: $0) }
            transport.send(Packet(type: .pong, seq: packet.seq, payload: pongPayload))

        case .pong:
            guard packet.payload.count >= 8 else { return }
            let sentUs = packet.payload.withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
            let nowUs = Packet.nowMicros()
            if nowUs >= sentUs {
                let rttMs = Double(nowUs - sentUs) / 1000.0
                rttSamplesMs.append(rttMs)
                if rttSamplesMs.count > 300 {
                    rttSamplesMs.removeFirst(rttSamplesMs.count - 300)
                }
                notifySnapshot()
            }

        case .clientStats:
            guard let stats = try? JSONDecoder().decode(ClientStats.self, from: packet.payload) else { return }
            let droppedDelta = max(0, stats.droppedFrames - lastClientDropped)
            lastClientDropped = stats.droppedFrames
            let newBitrate = bitrateController.update(
                rttMs: stats.rttMs,
                droppedDelta: droppedDelta,
                transport: stats.transport
            )
            encoder.updateBitrate(kbps: newBitrate)
            sendServerStatusLocked()
            notifySnapshot()

        case .keyframeRequest:
            encoder.requestKeyframe()

        default:
            break
        }
    }

    private func scheduleDebouncedRotationLocked() {
        rotationDebounceWorkItem?.cancel()
        let gen = sessionGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGeneration == gen, self.activeClientHello != nil else { return }
            self.applyResolvedDimensionsLocked()
            self.reconfigurePipelineLocked()
            self.notifySnapshot()
        }
        rotationDebounceWorkItem = item
        stateQueue.asyncAfter(deadline: .now() + .milliseconds(300), execute: item)
    }

    private func applyResolvedDimensionsLocked() {
        let scaledLong = Int(Double(nativeLongSide) * resolutionScale)
        let scaledShort = Int(Double(nativeShortSide) * resolutionScale)
        let resolved = orientationMode.resolvedDimensions(
            nativeLong: scaledLong,
            nativeShort: scaledShort,
            phonePhysicalPortrait: phonePhysicalPortrait
        )
        activeWidth = resolved.width
        activeHeight = resolved.height
    }

    private func persistCurrentPhoneProfileLocked() {
        guard let name = activeClientHello?.deviceName else { return }
        let profile = PhoneProfile(
            deviceName: name,
            orientationMode: orientationMode,
            placement: placement,
            preferredRefreshRate: activeRefreshRate,
            preferredCodec: preferredCodec,
            resolutionScale: resolutionScale
        )
        prefsStore.save(profile)
    }

    private func applyPlacementLocked(_ placement: DisplayPlacement, to displayID: CGDirectDisplayID) {
        isApplyingLayout = true
        DisplayLayoutManager.applyPlacement(placement, to: displayID)
        // Release guard shortly after WindowServer delivers its reconfiguration callback
        stateQueue.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
            self?.isApplyingLayout = false
        }
    }

    private func reconfigurePipelineLocked() {
        guard let hello = activeClientHello else { return }
        sessionGeneration &+= 1
        let myGen = sessionGeneration

        let targetCodec: CodecKind = (preferredCodec == .hevc && hello.supportsHevc && VideoEncoder.supportsHEVC())
            ? .hevc
            : .h264

        do {
            if mode == .extend {
                let cfg = DisplayConfig(
                    width: activeWidth,
                    height: activeHeight,
                    refreshRate: activeRefreshRate,
                    hiDPI: false,
                    dpi: hello.dpi
                )
                // Reconfiguring in-place preserves windows currently on the phone display!
                activeDisplayID = try displayManager.ensureDisplay(
                    name: "SidePane (\(hello.deviceName))",
                    config: cfg,
                    supportedRefreshRates: hello.supportedRefreshRates
                )
                setFastActiveDisplayID(activeDisplayID)
                // Re-anchor display position immediately after creation, rotation, or resolution change
                applyPlacementLocked(placement, to: activeDisplayID)
            } else {
                displayManager.destroyDisplay()
                activeDisplayID = CGMainDisplayID()
                setFastActiveDisplayID(activeDisplayID)
            }

            try encoder.configure(
                width: activeWidth,
                height: activeHeight,
                fps: activeRefreshRate,
                codec: targetCodec,
                bitrateKbps: bitrateController.currentBitrateKbps
            )
            captureManager.setBatterySaver(enabled: batterySaverEnabled)

            let serverHello = ServerHello(
                protocolVersion: 1,
                hostName: Host.current().localizedName ?? "Mac",
                codec: encoder.activeCodec,
                width: activeWidth,
                height: activeHeight,
                refreshRate: activeRefreshRate,
                mode: mode,
                batterySaver: batterySaverEnabled,
                orientationMode: orientationMode.rawValue
            )
            if let data = try? JSONEncoder().encode(serverHello) {
                transport.send(Packet(type: .serverHello, payload: data))
            }

            let targetID = activeDisplayID
            let w = activeWidth
            let h = activeHeight
            let fps = activeRefreshRate
            let isExtend = (mode == .extend)

            Task { [weak self] in
                guard let self else { return }
                if isExtend {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                // Guard against mid-rotation unplug or newer reconfiguration
                let stillValid = self.stateQueue.sync { self.sessionGeneration == myGen && self.activeClientHello != nil }
                guard stillValid else { return }

                // Re-apply placement once WindowServer settles the new mode dimensions
                if isExtend {
                    self.stateQueue.async {
                        if self.sessionGeneration == myGen, let spID = self.displayManager.displayID {
                            self.applyPlacementLocked(self.placement, to: spID)
                            self.notifySnapshot()
                        }
                    }
                }

                do {
                    try await self.captureManager.startCapture(displayID: targetID, width: w, height: h, fps: fps)
                } catch {
                    self.stateQueue.async {
                        guard self.sessionGeneration == myGen else { return }
                        self.lastError = error.localizedDescription
                        self.notifySnapshot()
                    }
                }
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func handleClientDisconnectedLocked() {
        sessionGeneration &+= 1
        rotationDebounceWorkItem?.cancel()
        rotationDebounceWorkItem = nil
        stopPingTimer()
        isConnectingState = false
        activeClientHello = nil
        staticThrottleActive = false
        encoder.stop()
        Task {
            await captureManager.stopCapture()
        }
        displayManager.destroyDisplay()
        notifySnapshot()
    }

    private func startPingTimer() {
        stopPingTimer()
        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.transport.isClientConnected else { return }
            var nowBE = Packet.nowMicros().bigEndian
            let data = withUnsafeBytes(of: &nowBE) { Data($0) }
            self.transport.send(Packet(type: .ping, payload: data))
        }
        self.pingTimer = timer
        timer.resume()
    }

    private func stopPingTimer() {
        pingTimer?.cancel()
        pingTimer = nil
    }

    private func sendServerStatusLocked() {
        let status = ServerStatus(
            mode: mode,
            codec: encoder.activeCodec,
            bitrateKbps: bitrateController.currentBitrateKbps,
            fps: activeRefreshRate,
            staticThrottleActive: staticThrottleActive,
            orientationMode: orientationMode.rawValue
        )
        if let data = try? JSONEncoder().encode(status) {
            transport.send(Packet(type: .serverStatus, payload: data))
        }
    }

    private func buildSnapshotLocked() -> SessionSnapshot {
        let avgRtt = rttSamplesMs.isEmpty ? 0.0 : (rttSamplesMs.reduce(0, +) / Double(rttSamplesMs.count))
        let sortedRtt = rttSamplesMs.sorted()
        let p95Rtt = sortedRtt.isEmpty ? 0.0 : sortedRtt[min(sortedRtt.count - 1, Int(Double(sortedRtt.count) * 0.95))]
        let avgLatency = rttSamplesMs.isEmpty ? 0.0 : (avgRtt / 2.0 + 4.0)
        let p95Latency = sortedRtt.isEmpty ? 0.0 : (p95Rtt / 2.0 + 4.0)

        let connected = transport.isClientConnected && activeClientHello != nil
        let connState: ConnectionState
        if let err = lastError, !err.isEmpty {
            connState = .error(err)
        } else if connected {
            connState = .connected
        } else if isConnectingState {
            connState = .connecting
        } else {
            connState = .disconnected
        }

        let displays = DisplayLayoutManager.activeDisplays(sidePaneDisplayID: displayManager.displayID)
        let profiles = prefsStore.allProfiles().values.sorted { $0.deviceName < $1.deviceName }

        return SessionSnapshot(
            connectionState: connState,
            isConnected: connected,
            deviceName: activeClientHello?.deviceName ?? "No phone connected",
            transport: activeTransport,
            mode: mode,
            codec: encoder.activeCodec,
            width: activeWidth,
            height: activeHeight,
            resolutionScale: resolutionScale,
            refreshRate: activeRefreshRate,
            supportedRefreshRates: activeClientHello?.supportedRefreshRates ?? [30, 60, 90, 120],
            orientationMode: orientationMode,
            phoneRotationLocked: phoneRotationLocked,
            placement: placement,
            activeDisplays: displays,
            batterySaver: batterySaverEnabled,
            staticThrottleActive: staticThrottleActive,
            bitrateKbps: bitrateController.currentBitrateKbps,
            avgLatencyMs: avgLatency,
            p95LatencyMs: p95Latency,
            droppedFrames: lastClientDropped + transport.hostDroppedVideoPackets,
            sentFrames: sentFrames,
            adbStatus: adbManager.status,
            permissions: PermissionsManager.currentStatus(),
            rememberedProfiles: profiles,
            lastError: lastError
        )
    }

    private func notifySnapshot() {
        let snapshot = buildSnapshotLocked()
        DispatchQueue.main.async { [weak self] in
            self?.onSnapshotChanged?(snapshot)
        }
    }
}
