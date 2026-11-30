import Foundation
import Network

/// TCP server + Bonjour (_sidepane._tcp) advertiser serving both USB (adb reverse) and Wi-Fi clients.
public final class TransportServer {
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.sidepane.transport", qos: .userInteractive)
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private var framer = PacketFramer()
    private var pendingSends: Int = 0
    /// Allow 2 packets in flight (1 flushing in kernel + 1 staged) so 60fps never halves to 30fps,
    /// while still bounding TCP send queue to <= 33 ms.
    private let maxPendingVideoPackets = 2

    public private(set) var hostDroppedVideoPackets: Int = 0

    public var onClientConnected: ((String) -> Void)?
    public var onClientDisconnected: (() -> Void)?
    public var onPacketReceived: ((Packet) -> Void)?
    public var onError: ((Error) -> Void)?

    public var isClientConnected: Bool {
        activeConnection != nil
    }

    public init(port: UInt16 = SidePaneConstants.defaultPort) {
        self.port = port
    }

    public func start() throws {
        stop()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5
        tcpOptions.keepaliveInterval = 2
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "com.sidepane.transport", code: 3001, userInfo: [NSLocalizedDescriptionKey: "Invalid port \(port)"])
        }

        let newListener = try NWListener(using: params, on: nwPort)
        // Advertise via Bonjour so Android NsdManager discovers the Mac automatically on Wi-Fi
        newListener.service = NWListener.Service(
            name: Host.current().localizedName ?? "Mac",
            type: SidePaneConstants.bonjourServiceType
        )

        newListener.stateUpdateHandler = { [weak self] state in
            if case .failed(let err) = state {
                self?.onError?(err)
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        newListener.start(queue: queue)
        self.listener = newListener
    }

    public func stop() {
        activeConnection?.cancel()
        activeConnection = nil
        listener?.cancel()
        listener = nil
        pendingSends = 0
    }

    public func disconnectActiveClient() {
        queue.async { [weak self] in
            self?.disconnectCurrent()
        }
    }

    /// Sends a packet. Non-keyframe video frames are dropped cleanly if the TCP socket backs up
    /// to guarantee <50 ms latency instead of building bufferbloat.
    public func send(_ packet: Packet) {
        queue.async { [weak self] in
            guard let self, let conn = self.activeConnection else { return }

            let isDroppableVideo = packet.type == .videoFrame && !packet.flags.contains(.keyframe)
            if isDroppableVideo && self.pendingSends >= self.maxPendingVideoPackets {
                self.hostDroppedVideoPackets += 1
                return
            }

            let data = packet.serialize()
            self.pendingSends += 1
            conn.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.pendingSends = max(0, self.pendingSends - 1)
                if error != nil {
                    self.disconnectCurrent()
                }
            })
        }
    }

    private func accept(_ connection: NWConnection) {
        // Replace any stale client session cleanly (handles fast USB unplug/replug reconnects)
        if let old = activeConnection {
            old.cancel()
            activeConnection = nil
        }

        framer = PacketFramer()
        pendingSends = 0
        hostDroppedVideoPackets = 0
        activeConnection = connection

        let remoteDesc = "\(connection.endpoint)"
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onClientConnected?(remoteDesc)
                self.receiveNext(on: connection)
            case .failed, .cancelled:
                if self.activeConnection === connection {
                    self.disconnectCurrent()
                }
            default:
                break
            }
        }

        connection.start(queue: queue)
    }

    private func receiveNext(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    let packets = try self.framer.append(data)
                    for pkt in packets {
                        self.onPacketReceived?(pkt)
                    }
                } catch {
                    self.disconnectCurrent()
                    return
                }
            }
            if isComplete || error != nil {
                if self.activeConnection === connection {
                    self.disconnectCurrent()
                }
                return
            }
            self.receiveNext(on: connection)
        }
    }

    private func disconnectCurrent() {
        guard let conn = activeConnection else { return }
        activeConnection = nil
        pendingSends = 0
        conn.cancel()
        onClientDisconnected?()
    }
}
