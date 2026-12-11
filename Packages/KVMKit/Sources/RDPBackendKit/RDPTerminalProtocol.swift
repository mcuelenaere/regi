// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation

/// Wire-protocol constants for `rdpty` (`rdpty::v1` over RDP DRDYNVC).
///
/// Every message in the DVC byte stream uses a 9-byte little-endian header
/// multiplexing up to 32 parallel ConPTY shells over a single open DVC:
/// `[type: UInt8][sessionID: UInt32 LE][payloadLen: UInt32 LE][payload: payloadLen bytes]`.
public enum RDPTerminalProtocol {
    /// Default RDP Dynamic Virtual Channel name advertised by `rdpty.exe`.
    public static let channelName = "rdpty::v1"
    /// Reserved session ID for channel-wide control frames (`Ping`, `Pong`, channel errors).
    public static let controlSessionID: UInt32 = 0
    /// Default shell session ID spawned eagerly in `rdpty --immediate` mode.
    public static let immediateSessionID: UInt32 = 1
    /// Frame header length: 1-byte type tag + 4-byte LE session ID + 4-byte LE payload length.
    public static let frameHeaderLength = 9
    /// Defensive maximum frame payload length (1 MiB), matching `rdpty::protocol::MAX_PAYLOAD_LEN`.
    public static let maxPayloadLength = 1024 * 1024
    /// Maximum simultaneous ConPTY shells per DVC connection (`rdpty::bridge::MAX_CONCURRENT_SHELLS`).
    public static let maxConcurrentShells = 32
}

/// Multiplexed framed message exchanged with `rdpty` over the `rdpty::v1` dynamic virtual channel.
public enum RDPTerminalFrame: Equatable, Sendable {
    /// Raw VT100/ANSI terminal bytes (`0x01`, bidirectional) for `sessionID`.
    case data(sessionID: UInt32, data: Data)
    /// Terminal resize notification (`0x02`, client → server) for `sessionID`.
    case resize(sessionID: UInt32, cols: UInt16, rows: UInt16)
    /// Remote shell exit code (`0x03`, server → client) for `sessionID`.
    case exit(sessionID: UInt32, exitCode: UInt32)
    /// Server-side UTF-8 error message (`0x04`, server → client; `sessionID == 0` is channel-wide).
    case error(sessionID: UInt32, message: String)
    /// Spawn a new parallel ConPTY shell under `sessionID` (`0x05`, client → server).
    case start(sessionID: UInt32, cols: UInt16, rows: UInt16, command: String)
    /// Channel-level liveness / RTT probe (`0x06`, bidirectional; `sessionID = 0` on wire).
    case ping(Data)
    /// Echoed response to `ping` (`0x07`, bidirectional; `sessionID = 0` on wire).
    case pong(Data)
    /// Terminate `sessionID` without closing sibling shells or the DVC (`0x08`, client → server).
    case close(sessionID: UInt32)

    private enum Tag {
        static let data: UInt8 = 0x01
        static let resize: UInt8 = 0x02
        static let exit: UInt8 = 0x03
        static let error: UInt8 = 0x04
        static let start: UInt8 = 0x05
        static let ping: UInt8 = 0x06
        static let pong: UInt8 = 0x07
        static let close: UInt8 = 0x08
    }

    /// The session ID carried on the wire (`0` for `ping`/`pong`).
    public var sessionID: UInt32 {
        switch self {
        case let .data(sessionID, _),
             let .resize(sessionID, _, _),
             let .exit(sessionID, _),
             let .error(sessionID, _),
             let .start(sessionID, _, _, _),
             let .close(sessionID):
            sessionID
        case .ping, .pong:
            RDPTerminalProtocol.controlSessionID
        }
    }

    public func encode() -> Data {
        var out = Data()
        encode(into: &out)
        return out
    }

    public func encode(into out: inout Data) {
        switch self {
        case let .data(sessionID, bytes):
            Self.writeRawFrame(into: &out, tag: Tag.data, sessionID: sessionID, payload: bytes)
        case let .resize(sessionID, cols, rows):
            var payload = Data(capacity: 4)
            Self.appendLE(cols, to: &payload)
            Self.appendLE(rows, to: &payload)
            Self.writeRawFrame(into: &out, tag: Tag.resize, sessionID: sessionID, payload: payload)
        case let .exit(sessionID, code):
            var payload = Data(capacity: 4)
            Self.appendLE(code, to: &payload)
            Self.writeRawFrame(into: &out, tag: Tag.exit, sessionID: sessionID, payload: payload)
        case let .error(sessionID, message):
            Self.writeRawFrame(into: &out, tag: Tag.error, sessionID: sessionID, payload: Data(message.utf8))
        case let .start(sessionID, cols, rows, command):
            let cmdBytes = Data(command.utf8)
            var payload = Data(capacity: 4 + cmdBytes.count)
            Self.appendLE(cols, to: &payload)
            Self.appendLE(rows, to: &payload)
            payload.append(cmdBytes)
            Self.writeRawFrame(into: &out, tag: Tag.start, sessionID: sessionID, payload: payload)
        case let .ping(bytes):
            Self.writeRawFrame(into: &out, tag: Tag.ping, sessionID: RDPTerminalProtocol.controlSessionID, payload: bytes)
        case let .pong(bytes):
            Self.writeRawFrame(into: &out, tag: Tag.pong, sessionID: RDPTerminalProtocol.controlSessionID, payload: bytes)
        case let .close(sessionID):
            Self.writeRawFrame(into: &out, tag: Tag.close, sessionID: sessionID, payload: Data())
        }
    }

    public static func decode(tag: UInt8, sessionID: UInt32, payload: Data) throws -> RDPTerminalFrame {
        switch tag {
        case Tag.data:
            return .data(sessionID: sessionID, data: payload)
        case Tag.resize:
            guard payload.count == 4 else {
                throw RDPTerminalProtocolError.invalidPayload(kind: "Resize", expected: "4 bytes", got: payload.count)
            }
            let cols = readLEUInt16(payload, offset: 0)
            let rows = readLEUInt16(payload, offset: 2)
            return .resize(sessionID: sessionID, cols: cols, rows: rows)
        case Tag.exit:
            guard payload.count == 4 else {
                throw RDPTerminalProtocolError.invalidPayload(kind: "Exit", expected: "4 bytes", got: payload.count)
            }
            return .exit(sessionID: sessionID, exitCode: readLEUInt32(payload, offset: 0))
        case Tag.error:
            guard let message = String(data: payload, encoding: .utf8) else {
                throw RDPTerminalProtocolError.invalidUTF8
            }
            return .error(sessionID: sessionID, message: message)
        case Tag.start:
            guard payload.count >= 4 else {
                throw RDPTerminalProtocolError.invalidPayload(kind: "Start", expected: ">= 4 bytes", got: payload.count)
            }
            let cols = readLEUInt16(payload, offset: 0)
            let rows = readLEUInt16(payload, offset: 2)
            let cmdStart = payload.index(payload.startIndex, offsetBy: 4)
            guard let command = String(data: payload[cmdStart...], encoding: .utf8) else {
                throw RDPTerminalProtocolError.invalidUTF8
            }
            return .start(sessionID: sessionID, cols: cols, rows: rows, command: command)
        case Tag.ping:
            return .ping(payload)
        case Tag.pong:
            return .pong(payload)
        case Tag.close:
            guard payload.isEmpty else {
                throw RDPTerminalProtocolError.invalidPayload(kind: "Close", expected: "0 bytes", got: payload.count)
            }
            return .close(sessionID: sessionID)
        default:
            throw RDPTerminalProtocolError.unknownFrameType(tag)
        }
    }

    private static func writeRawFrame(into out: inout Data, tag: UInt8, sessionID: UInt32, payload: Data) {
        out.reserveCapacity(out.count + RDPTerminalProtocol.frameHeaderLength + payload.count)
        out.append(tag)
        appendLE(sessionID, to: &out)
        appendLE(UInt32(payload.count), to: &out)
        out.append(payload)
    }

    private static func appendLE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    static func readLEUInt16(_ data: Data, offset: Int) -> UInt16 {
        let i0 = data.index(data.startIndex, offsetBy: offset)
        let i1 = data.index(after: i0)
        return UInt16(data[i0]) | (UInt16(data[i1]) << 8)
    }

    static func readLEUInt32(_ data: Data, offset: Int) -> UInt32 {
        let i0 = data.index(data.startIndex, offsetBy: offset)
        let i1 = data.index(after: i0)
        let i2 = data.index(after: i1)
        let i3 = data.index(after: i2)
        return UInt32(data[i0])
            | (UInt32(data[i1]) << 8)
            | (UInt32(data[i2]) << 16)
            | (UInt32(data[i3]) << 24)
    }
}

public enum RDPTerminalProtocolError: Error, Equatable, Sendable, CustomStringConvertible {
    case unknownFrameType(UInt8)
    case payloadTooLarge(Int)
    case invalidPayload(kind: String, expected: String, got: Int)
    case invalidUTF8

    public var description: String {
        switch self {
        case let .unknownFrameType(tag):
            "unknown frame type: 0x\(String(format: "%02x", tag))"
        case let .payloadTooLarge(length):
            "frame payload too large: \(length) bytes (max \(RDPTerminalProtocol.maxPayloadLength))"
        case let .invalidPayload(kind, expected, got):
            "invalid \(kind) payload length: expected \(expected), got \(got)"
        case .invalidUTF8:
            "invalid UTF-8 in string payload"
        }
    }
}

/// Incremental stream decoder turning arbitrary DVC byte chunks into `RDPTerminalFrame`s.
public struct RDPTerminalFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func push(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        buffer.append(bytes)
    }

    public mutating func nextFrame() throws -> RDPTerminalFrame? {
        guard buffer.count >= RDPTerminalProtocol.frameHeaderLength else {
            return nil
        }

        let start = buffer.startIndex
        let tag = buffer[start]
        let sessionID = RDPTerminalFrame.readLEUInt32(buffer, offset: 1)
        let payloadLength = Int(RDPTerminalFrame.readLEUInt32(buffer, offset: 5))

        if payloadLength > RDPTerminalProtocol.maxPayloadLength {
            buffer.removeAll(keepingCapacity: false)
            throw RDPTerminalProtocolError.payloadTooLarge(payloadLength)
        }

        let totalLength = RDPTerminalProtocol.frameHeaderLength + payloadLength
        guard buffer.count >= totalLength else {
            return nil
        }

        let payloadStart = buffer.index(start, offsetBy: RDPTerminalProtocol.frameHeaderLength)
        let payloadEnd = buffer.index(start, offsetBy: totalLength)
        let payload = Data(buffer[payloadStart ..< payloadEnd])

        if totalLength == buffer.count {
            buffer.removeAll(keepingCapacity: true)
        } else {
            buffer.removeSubrange(start ..< payloadEnd)
        }

        return try RDPTerminalFrame.decode(tag: tag, sessionID: sessionID, payload: payload)
    }
}
