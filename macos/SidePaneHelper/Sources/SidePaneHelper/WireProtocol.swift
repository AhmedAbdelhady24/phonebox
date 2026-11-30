import Foundation

public enum SidePaneConstants {
    public static let magic: [UInt8] = [0x53, 0x50, 0x4E, 0x31] // "SPN1"
    public static let headerSize = 24
    public static let defaultPort: UInt16 = 27183
    public static let bonjourServiceType = "_sidepane._tcp"
    public static let maxPayloadSize: UInt32 = 16 * 1024 * 1024
}

public enum MessageType: UInt8, Codable {
    case clientHello = 0x01
    case serverHello = 0x02
    case videoConfig = 0x03
    case videoFrame = 0x04
    case touchInput = 0x05
    case displayUpdate = 0x06
    case ping = 0x07
    case pong = 0x08
    case clientStats = 0x09
    case keyframeRequest = 0x0A
    case serverStatus = 0x0B
}

public struct PacketFlags: OptionSet {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let hevc = PacketFlags(rawValue: 1 << 0)
    public static let keyframe = PacketFlags(rawValue: 1 << 1)
}

public enum CodecKind: String, Codable, CaseIterable {
    case h264
    case hevc
}

public enum DisplayModeKind: String, Codable, CaseIterable {
    case extend
    case mirror
}

public enum TransportKind: String, Codable {
    case usb
    case wifi
}

public struct Packet {
    public let type: MessageType
    public let flags: PacketFlags
    public let seq: UInt32
    public let timestampUs: UInt64
    public let payload: Data

    public init(
        type: MessageType,
        flags: PacketFlags = [],
        seq: UInt32 = 0,
        timestampUs: UInt64 = Packet.nowMicros(),
        payload: Data = Data()
    ) {
        self.type = type
        self.flags = flags
        self.seq = seq
        self.timestampUs = timestampUs
        self.payload = payload
    }

    public static func nowMicros() -> UInt64 {
        UInt64(DispatchTime.now().uptimeNanoseconds / 1_000)
    }

    public func serialize() -> Data {
        var data = Data(capacity: SidePaneConstants.headerSize + payload.count)
        data.append(contentsOf: SidePaneConstants.magic)
        data.append(type.rawValue)
        data.append(flags.rawValue)
        data.append(contentsOf: [0, 0]) // reserved
        var seqBE = seq.bigEndian
        var tsBE = timestampUs.bigEndian
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &seqBE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &tsBE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenBE) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }
}

public enum PacketFrameError: Error, Equatable {
    case invalidMagic
    case unknownMessageType(UInt8)
    case payloadTooLarge(UInt32)
}

/// Incremental TCP stream deframer for SidePane packets.
public final class PacketFramer {
    private var buffer = Data()

    public init() {}

    public func append(_ chunk: Data) throws -> [Packet] {
        buffer.append(chunk)
        var packets: [Packet] = []

        while buffer.count >= SidePaneConstants.headerSize {
            let magicBytes = [UInt8](buffer.prefix(4))
            guard magicBytes == SidePaneConstants.magic else {
                buffer.removeAll(keepingCapacity: false)
                throw PacketFrameError.invalidMagic
            }

            let rawType = buffer[buffer.startIndex + 4]
            guard let msgType = MessageType(rawValue: rawType) else {
                buffer.removeAll(keepingCapacity: false)
                throw PacketFrameError.unknownMessageType(rawType)
            }

            let flags = PacketFlags(rawValue: buffer[buffer.startIndex + 5])
            let seq = readUInt32BE(at: 8)
            let ts = readUInt64BE(at: 12)
            let payloadLen = readUInt32BE(at: 20)

            guard payloadLen <= SidePaneConstants.maxPayloadSize else {
                buffer.removeAll(keepingCapacity: false)
                throw PacketFrameError.payloadTooLarge(payloadLen)
            }

            let totalLen = SidePaneConstants.headerSize + Int(payloadLen)
            if buffer.count < totalLen {
                break
            }

            let payloadStart = buffer.startIndex + SidePaneConstants.headerSize
            let payloadEnd = buffer.startIndex + totalLen
            let payload = Data(buffer[payloadStart..<payloadEnd])
            buffer.removeSubrange(buffer.startIndex..<payloadEnd)

            packets.append(Packet(type: msgType, flags: flags, seq: seq, timestampUs: ts, payload: payload))
        }

        return packets
    }

    private func readUInt32BE(at offset: Int) -> UInt32 {
        let idx = buffer.startIndex + offset
        let b0 = UInt32(buffer[idx]) << 24
        let b1 = UInt32(buffer[idx + 1]) << 16
        let b2 = UInt32(buffer[idx + 2]) << 8
        let b3 = UInt32(buffer[idx + 3])
        return b0 | b1 | b2 | b3
    }

    private func readUInt64BE(at offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(at: offset)) << 32
        let lo = UInt64(readUInt32BE(at: offset + 4))
        return hi | lo
    }
}

// MARK: - JSON Control Payloads

public struct ClientHello: Codable {
    public let protocolVersion: Int
    public let deviceName: String
    public let width: Int
    public let height: Int
    public let dpi: Int
    public let supportedRefreshRates: [Int]
    public let preferredRefreshRate: Int
    public let supportsHevc: Bool
    public let transport: TransportKind
    public let orientation: String
    public let physicalRotationDeg: Int?
    public let rotationLocked: Bool?
}

public struct ServerHello: Codable {
    public let protocolVersion: Int
    public let hostName: String
    public let codec: CodecKind
    public let width: Int
    public let height: Int
    public let refreshRate: Int
    public let mode: DisplayModeKind
    public let batterySaver: Bool
    public let orientationMode: String?
}

public struct DisplayUpdate: Codable {
    public let width: Int?
    public let height: Int?
    public let refreshRate: Int?
    public let orientation: String?
    public let physicalRotationDeg: Int?
    public let rotationLocked: Bool?
    public let preferredCodec: CodecKind?
    public let batterySaver: Bool?
}

public struct ClientStats: Codable {
    public let decodedFrames: Int
    public let droppedFrames: Int
    public let avgDecodeMs: Double
    public let rttMs: Double
    public let transport: TransportKind
}

public struct ServerStatus: Codable {
    public let mode: DisplayModeKind
    public let codec: CodecKind
    public let bitrateKbps: Int
    public let fps: Int
    public let staticThrottleActive: Bool
    public let orientationMode: String?
}

// MARK: - Binary Touch Payload (20 bytes)

public enum TouchAction: UInt8 {
    case move = 0
    case leftDown = 1
    case leftUp = 2
    case leftDrag = 3
    case rightClick = 4
    case scroll = 5
}

public struct TouchEventPacket: Equatable {
    public static let byteSize = 20

    public let action: TouchAction
    public let pointerCount: UInt8
    public let x: Float
    public let y: Float
    public let scrollDx: Float
    public let scrollDy: Float

    public init(
        action: TouchAction,
        pointerCount: UInt8 = 1,
        x: Float,
        y: Float,
        scrollDx: Float = 0,
        scrollDy: Float = 0
    ) {
        self.action = action
        self.pointerCount = pointerCount
        self.x = x
        self.y = y
        self.scrollDx = scrollDx
        self.scrollDy = scrollDy
    }

    public func serialize() -> Data {
        var data = Data(capacity: Self.byteSize)
        data.append(action.rawValue)
        data.append(pointerCount)
        data.append(contentsOf: [0, 0])
        var xBits = x.bitPattern.bigEndian
        var yBits = y.bitPattern.bigEndian
        var dxBits = scrollDx.bitPattern.bigEndian
        var dyBits = scrollDy.bitPattern.bigEndian
        withUnsafeBytes(of: &xBits) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &yBits) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &dxBits) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &dyBits) { data.append(contentsOf: $0) }
        return data
    }

    public static func parse(from data: Data) -> TouchEventPacket? {
        guard data.count >= Self.byteSize,
              let action = TouchAction(rawValue: data[data.startIndex]) else {
            return nil
        }
        let pointerCount = data[data.startIndex + 1]
        let x = readFloatBE(data, offset: 4)
        let y = readFloatBE(data, offset: 8)
        let dx = readFloatBE(data, offset: 12)
        let dy = readFloatBE(data, offset: 16)
        return TouchEventPacket(action: action, pointerCount: pointerCount, x: x, y: y, scrollDx: dx, scrollDy: dy)
    }

    private static func readFloatBE(_ data: Data, offset: Int) -> Float {
        let i = data.startIndex + offset
        let bits = (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
        return Float(bitPattern: bits)
    }
}
