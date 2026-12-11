// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMCore
import Observation
import OSLog
import RDPKit

private let log = Logger(subsystem: "app.regi.mac", category: "rdp-terminal")

/// Minimal DVC transport surface used by `RDPTerminalController`, abstracted so
/// unit tests can drive the controller without a live NIO channel.
protocol RDPTerminalTransport: AnyObject, Sendable {
    var channelID: UInt32 { get }
    var isEnded: Bool { get }
    @discardableResult func send(_ payload: Data) -> Bool
    @discardableResult func close() -> Bool
}

extension RDPDynamicChannelSession: RDPTerminalTransport {}

/// FIFO event stream from RDPKit's session thread onto `@MainActor`.
enum RDPTerminalEvent: Sendable {
    case opened(RDPDynamicChannelSession)
    case data(channelID: UInt32, Data)
    case closed(channelID: UInt32)
}

/// Manages a multiplexed `rdpty::v1` Dynamic Virtual Channel for one `RDPBackend`
/// session, supporting up to `RDPTerminalProtocol.maxConcurrentShells` parallel
/// ConPTY shells over the single open DVC.
///
/// The Windows `rdpty.exe` tray agent initiates the DVC (`DYNVC_CREATE_REQ`) and
/// keeps it open while shells come and go. Each `openTerminal()` allocates a new
/// `sessionID`, sends `Frame::Start { sessionID, cols, rows, command }` on the
/// initial resize (or adopts an already-running `--immediate` session 1), and
/// routes `Data`/`Resize`/`Exit`/`Error`/`Close` frames by `sessionID`. Closing
/// a tab sends `Frame::Close { sessionID }` without closing sibling shells or
/// the DVC itself.
@MainActor
@Observable
final class RDPTerminalController {
    /// True while an `rdpty::v1` DVC is open and ready to serve shells.
    /// The concurrent-shell limit is enforced by `HostTerminals.open` (so callers
    /// see the limit error instead of "offers no terminal") and backstopped in
    /// `openTerminal()`.
    private(set) var canOpenTerminal = false

    @ObservationIgnored private var activeChannel: ChannelState?

    /// Maximum bytes buffered for an unclaimed `--immediate` shell (session 1) before a tab opens.
    static let maxPreOpenBufferBytes = 256 * 1024
    /// Maximum payload bytes per outbound `Frame::Data` (well under `RDPTerminalProtocol.maxPayloadLength`).
    static let maxOutboundDataChunkBytes = 64 * 1024
    private static let defaultCols: UInt16 = 120
    private static let defaultRows: UInt16 = 30

    private final class ShellSession {
        let sessionID: UInt32
        var hasStarted: Bool
        var isFinished = false
        var outputContinuation: AsyncStream<Data>.Continuation?
        var endReason: String?

        init(
            sessionID: UInt32,
            hasStarted: Bool,
            outputContinuation: AsyncStream<Data>.Continuation
        ) {
            self.sessionID = sessionID
            self.hasStarted = hasStarted
            self.outputContinuation = outputContinuation
        }

        func finish(reason: String?) {
            guard !isFinished else { return }
            isFinished = true
            if let reason, endReason == nil {
                endReason = reason
            }
            outputContinuation?.finish()
            outputContinuation = nil
        }
    }

    private final class ChannelState {
        let transport: any RDPTerminalTransport
        var decoder = RDPTerminalFrameDecoder()
        var isClosed = false
        /// Client-started shells start at 2 so session 1 remains reserved for `rdpty --immediate`.
        var nextSessionID: UInt32 = RDPTerminalProtocol.immediateSessionID + 1
        var shells: [UInt32: ShellSession] = [:]
        /// Buffered tail output for an eagerly-spawned `--immediate` shell (`session_id = 1`)
        /// that arrived before the user opened the first tab.
        var immediateBuffer: [Data] = []
        var immediateBufferedBytes = 0
        var immediateAvailable = false
        /// Set once session 1 has been adopted or exited so trailing `Data(1)` frames
        /// in flight after close can never re-arm `immediateAvailable`.
        var immediateConsumed = false

        init(transport: any RDPTerminalTransport) {
            self.transport = transport
        }

        var channelID: UInt32 { transport.channelID }

        func send(_ frame: RDPTerminalFrame) {
            guard !isClosed, !transport.isEnded else { return }
            _ = transport.send(frame.encode())
        }

        func allocateSessionID() -> UInt32 {
            let firstClientID = RDPTerminalProtocol.immediateSessionID + 1
            while nextSessionID <= RDPTerminalProtocol.immediateSessionID || shells[nextSessionID] != nil {
                nextSessionID &+= 1
                if nextSessionID <= RDPTerminalProtocol.immediateSessionID {
                    nextSessionID = firstClientID
                }
            }
            let id = nextSessionID
            nextSessionID &+= 1
            if nextSessionID <= RDPTerminalProtocol.immediateSessionID {
                nextSessionID = firstClientID
            }
            return id
        }

        func appendImmediateData(_ bytes: Data, maxBytes: Int) {
            guard !bytes.isEmpty, maxBytes > 0 else { return }
            if bytes.count >= maxBytes {
                immediateBuffer = [Data(bytes.suffix(maxBytes))]
                immediateBufferedBytes = maxBytes
                return
            }
            immediateBuffer.append(bytes)
            immediateBufferedBytes += bytes.count
            var overflow = immediateBufferedBytes - maxBytes
            while overflow > 0, !immediateBuffer.isEmpty {
                let firstCount = immediateBuffer[0].count
                if firstCount <= overflow {
                    immediateBuffer.removeFirst()
                    immediateBufferedBytes -= firstCount
                    overflow -= firstCount
                } else {
                    immediateBuffer[0] = Data(immediateBuffer[0].dropFirst(overflow))
                    immediateBufferedBytes -= overflow
                    overflow = 0
                }
            }
        }

        func clearImmediateBuffer() {
            immediateBuffer.removeAll()
            immediateBufferedBytes = 0
            immediateAvailable = false
        }

        func finishAllShells(reason: String?) {
            isClosed = true
            clearImmediateBuffer()
            immediateConsumed = true
            let active = shells.values
            shells.removeAll()
            for shell in active {
                shell.finish(reason: reason)
            }
        }
    }

    func channelOpened(_ transport: any RDPTerminalTransport) {
        if let existing = activeChannel {
            existing.finishAllShells(reason: nil)
            _ = existing.transport.close()
        }
        activeChannel = ChannelState(transport: transport)
        refreshAvailability()
        log.info("rdpty DVC opened (channelID=\(transport.channelID, privacy: .public))")
    }

    func channelReceivedData(channelID: UInt32, data: Data) {
        guard let channel = activeChannel, channel.channelID == channelID, !channel.isClosed else { return }
        channel.decoder.push(data)
        while !channel.isClosed {
            let frame: RDPTerminalFrame?
            do {
                frame = try channel.decoder.nextFrame()
            } catch RDPTerminalProtocolError.unknownFrameType(let tag) {
                // The length-delimited frame was already consumed by nextFrame(); ignore
                // unrecognised tags so future rdpty minor additions don't kill active shells.
                log.warning("ignoring unknown rdpty frame type 0x\(String(format: "%02x", tag), privacy: .public) on channel \(channelID, privacy: .public)")
                continue
            } catch {
                log.warning("rdpty protocol error on channel \(channelID, privacy: .public): \(String(describing: error), privacy: .public)")
                failChannel(reason: "Terminal protocol error: \(error)")
                return
            }
            guard let frame else { break }
            handle(frame, on: channel)
        }
    }

    func channelClosed(channelID: UInt32) {
        guard let channel = activeChannel, channel.channelID == channelID else { return }
        activeChannel = nil
        channel.finishAllShells(reason: nil)
        refreshAvailability()
        log.info("rdpty DVC closed by host (channelID=\(channelID, privacy: .public))")
    }

    func openTerminal() throws -> GuestTerminal {
        guard let channel = activeChannel,
              !channel.isClosed,
              !channel.transport.isEnded,
              channel.shells.count < RDPTerminalProtocol.maxConcurrentShells
        else {
            throw GuestTerminalError.unavailable
        }

        let (output, continuation) = AsyncStream.makeStream(of: Data.self)
        let adoptingImmediate = channel.immediateAvailable
            && !channel.immediateConsumed
            && channel.shells[RDPTerminalProtocol.immediateSessionID] == nil
        let sessionID: UInt32
        if adoptingImmediate {
            sessionID = RDPTerminalProtocol.immediateSessionID
            channel.immediateConsumed = true
            for chunk in channel.immediateBuffer {
                continuation.yield(chunk)
            }
            channel.clearImmediateBuffer()
        } else {
            sessionID = channel.allocateSessionID()
        }

        let shell = ShellSession(
            sessionID: sessionID,
            hasStarted: adoptingImmediate,
            outputContinuation: continuation
        )
        channel.shells[sessionID] = shell
        refreshAvailability()
        log.info("opened rdpty shell session \(sessionID, privacy: .public) on channel \(channel.channelID, privacy: .public) (immediate=\(adoptingImmediate, privacy: .public))")

        return GuestTerminal(
            output: output,
            onSend: { [channel, shell] bytes in
                guard !channel.isClosed, !shell.isFinished else { return }
                if !shell.hasStarted {
                    shell.hasStarted = true
                    channel.send(.start(
                        sessionID: sessionID,
                        cols: Self.defaultCols,
                        rows: Self.defaultRows,
                        command: ""
                    ))
                }
                guard !bytes.isEmpty else { return }
                var offset = bytes.startIndex
                while offset < bytes.endIndex {
                    let end = bytes.index(
                        offset,
                        offsetBy: Self.maxOutboundDataChunkBytes,
                        limitedBy: bytes.endIndex
                    ) ?? bytes.endIndex
                    channel.send(.data(sessionID: sessionID, data: Data(bytes[offset ..< end])))
                    offset = end
                }
            },
            onResize: { [channel, shell] rows, cols in
                guard !channel.isClosed, !shell.isFinished else { return }
                let c = UInt16(clamping: max(1, cols))
                let r = UInt16(clamping: max(1, rows))
                if !shell.hasStarted {
                    shell.hasStarted = true
                    channel.send(.start(sessionID: sessionID, cols: c, rows: r, command: ""))
                } else {
                    channel.send(.resize(sessionID: sessionID, cols: c, rows: r))
                }
            },
            onClose: { [weak self, channel, shell] in
                self?.closeShellFromClient(channel: channel, shell: shell)
            },
            endReason: { [shell] in
                shell.endReason
            }
        )
    }

    func reset(reason: String = "Disconnected") {
        let existing = activeChannel
        activeChannel = nil
        existing?.finishAllShells(reason: reason)
        refreshAvailability()
    }

    // MARK: - Frame handling

    private func handle(_ frame: RDPTerminalFrame, on channel: ChannelState) {
        switch frame {
        case let .data(sessionID, bytes):
            guard !bytes.isEmpty else { return }
            if let shell = channel.shells[sessionID] {
                shell.outputContinuation?.yield(bytes)
            } else if sessionID == RDPTerminalProtocol.immediateSessionID,
                      !channel.immediateConsumed,
                      !channel.isClosed
            {
                channel.immediateAvailable = true
                channel.appendImmediateData(bytes, maxBytes: Self.maxPreOpenBufferBytes)
            }

        case let .exit(sessionID, code):
            let reason = code == 0 ? "The shell exited" : "The shell exited with code \(code)"
            log.info("rdpty shell \(sessionID, privacy: .public) exited with code \(code, privacy: .public)")
            if sessionID == RDPTerminalProtocol.immediateSessionID {
                channel.immediateConsumed = true
                channel.clearImmediateBuffer()
            }
            if let shell = channel.shells.removeValue(forKey: sessionID) {
                shell.finish(reason: reason)
                refreshAvailability()
            }

        case let .error(sessionID, message):
            let reason = message.isEmpty ? "Terminal error" : "Terminal error: \(message)"
            log.warning("rdpty server error (session \(sessionID, privacy: .public)): \(message, privacy: .public)")
            if sessionID == RDPTerminalProtocol.controlSessionID {
                failChannel(reason: reason)
            } else {
                if sessionID == RDPTerminalProtocol.immediateSessionID {
                    channel.immediateConsumed = true
                    channel.clearImmediateBuffer()
                }
                if let shell = channel.shells.removeValue(forKey: sessionID) {
                    shell.finish(reason: reason)
                    refreshAvailability()
                }
            }

        case let .ping(payload):
            channel.send(.pong(payload))

        case .pong, .resize, .start, .close:
            break
        }
    }

    private func closeShellFromClient(channel: ChannelState, shell: ShellSession) {
        guard activeChannel === channel else { return }
        guard channel.shells[shell.sessionID] === shell else { return }
        channel.shells.removeValue(forKey: shell.sessionID)
        let shouldSendClose = shell.hasStarted && !shell.isFinished
        shell.finish(reason: nil)
        if shouldSendClose {
            channel.send(.close(sessionID: shell.sessionID))
        }
        refreshAvailability()
        log.info("closed rdpty shell session \(shell.sessionID, privacy: .public) from client")
    }

    private func failChannel(reason: String) {
        guard let channel = activeChannel else { return }
        activeChannel = nil
        channel.finishAllShells(reason: reason)
        _ = channel.transport.close()
        refreshAvailability()
    }

    private func refreshAvailability() {
        let available: Bool
        if let channel = activeChannel,
           !channel.isClosed,
           !channel.transport.isEnded
        {
            available = true
        } else {
            available = false
        }
        if canOpenTerminal != available {
            canOpenTerminal = available
        }
    }
}
