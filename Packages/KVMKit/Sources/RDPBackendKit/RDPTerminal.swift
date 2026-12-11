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
    /// True while an `rdpty::v1` DVC is open and below the concurrent shell cap.
    private(set) var canOpenTerminal = false

    @ObservationIgnored private var activeChannel: ChannelState?

    /// Maximum bytes buffered for an unclaimed `--immediate` shell (session 1) before a tab opens.
    private static let maxPreOpenBufferBytes = 256 * 1024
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
        var nextSessionID: UInt32 = 1
        var shells: [UInt32: ShellSession] = [:]
        /// Buffered output for an eagerly-spawned `--immediate` shell (`session_id = 1`)
        /// that arrived before the user opened the first tab.
        var immediateBuffer: [Data] = []
        var immediateBufferedBytes = 0
        var immediateAvailable = false

        init(transport: any RDPTerminalTransport) {
            self.transport = transport
        }

        var channelID: UInt32 { transport.channelID }

        func send(_ frame: RDPTerminalFrame) {
            guard !isClosed, !transport.isEnded else { return }
            _ = transport.send(frame.encode())
        }

        func allocateSessionID() -> UInt32 {
            while nextSessionID == RDPTerminalProtocol.controlSessionID || shells[nextSessionID] != nil {
                nextSessionID &+= 1
                if nextSessionID == RDPTerminalProtocol.controlSessionID {
                    nextSessionID = 1
                }
            }
            let id = nextSessionID
            nextSessionID &+= 1
            if nextSessionID == RDPTerminalProtocol.controlSessionID {
                nextSessionID = 1
            }
            return id
        }

        func finishAllShells(reason: String?) {
            isClosed = true
            immediateBuffer.removeAll()
            immediateBufferedBytes = 0
            immediateAvailable = false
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
            && channel.shells[RDPTerminalProtocol.immediateSessionID] == nil
        let sessionID: UInt32
        if adoptingImmediate {
            sessionID = RDPTerminalProtocol.immediateSessionID
            if channel.nextSessionID <= sessionID {
                channel.nextSessionID = sessionID &+ 1
            }
            for chunk in channel.immediateBuffer {
                continuation.yield(chunk)
            }
            channel.immediateBuffer.removeAll()
            channel.immediateBufferedBytes = 0
            channel.immediateAvailable = false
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

        let channelID = channel.channelID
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
                channel.send(.data(sessionID: sessionID, data: bytes))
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
            onClose: { [weak self] in
                self?.closeShellFromClient(channelID: channelID, sessionID: sessionID)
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
            } else if sessionID == RDPTerminalProtocol.immediateSessionID, !channel.isClosed {
                channel.immediateAvailable = true
                if channel.immediateBufferedBytes < Self.maxPreOpenBufferBytes {
                    let remaining = Self.maxPreOpenBufferBytes - channel.immediateBufferedBytes
                    let clipped = bytes.count <= remaining ? bytes : Data(bytes.prefix(remaining))
                    channel.immediateBuffer.append(clipped)
                    channel.immediateBufferedBytes += clipped.count
                }
            }

        case let .exit(sessionID, code):
            let reason = code == 0 ? "The shell exited" : "The shell exited with code \(code)"
            log.info("rdpty shell \(sessionID, privacy: .public) exited with code \(code, privacy: .public)")
            if let shell = channel.shells.removeValue(forKey: sessionID) {
                shell.finish(reason: reason)
                refreshAvailability()
            } else if sessionID == RDPTerminalProtocol.immediateSessionID {
                channel.immediateBuffer.removeAll()
                channel.immediateBufferedBytes = 0
                channel.immediateAvailable = false
            }

        case let .error(sessionID, message):
            let reason = message.isEmpty ? "Terminal error" : "Terminal error: \(message)"
            log.warning("rdpty server error (session \(sessionID, privacy: .public)): \(message, privacy: .public)")
            if sessionID == RDPTerminalProtocol.controlSessionID {
                failChannel(reason: reason)
            } else if let shell = channel.shells.removeValue(forKey: sessionID) {
                shell.finish(reason: reason)
                refreshAvailability()
            }

        case let .ping(payload):
            channel.send(.pong(payload))

        case .pong, .resize, .start, .close:
            break
        }
    }

    private func closeShellFromClient(channelID: UInt32, sessionID: UInt32) {
        guard let channel = activeChannel, channel.channelID == channelID else { return }
        guard let shell = channel.shells.removeValue(forKey: sessionID) else { return }
        let shouldSendClose = shell.hasStarted && !shell.isFinished
        shell.finish(reason: nil)
        if shouldSendClose {
            channel.send(.close(sessionID: sessionID))
        }
        refreshAvailability()
        log.info("closed rdpty shell session \(sessionID, privacy: .public) from client")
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
           !channel.transport.isEnded,
           channel.shells.count < RDPTerminalProtocol.maxConcurrentShells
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
