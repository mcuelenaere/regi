// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation

/// One interactive shell on a remote host — either a JetKVM OS Services
/// `guest-terminal` WebRTC data channel or an RDP `rdpty::v1` dynamic
/// virtual channel. Raw terminal bytes flow both ways while resizes and
/// clean teardown are forwarded to the backing transport.
@MainActor
public final class GuestTerminal {
    /// Raw terminal output, for an emulator. Ends when the shell does.
    public let output: AsyncStream<Data>

    private let onSend: (Data) -> Void
    private let onResize: (_ rows: Int, _ cols: Int) -> Void
    private let onClose: () -> Void
    private let fetchEndReason: () async -> String?
    private var size: (rows: Int, cols: Int)?

    public init(
        output: AsyncStream<Data>,
        onSend: @escaping (Data) -> Void,
        onResize: @escaping (_ rows: Int, _ cols: Int) -> Void,
        onClose: @escaping () -> Void,
        endReason: @escaping () async -> String?
    ) {
        self.output = output
        self.onSend = onSend
        self.onResize = onResize
        self.onClose = onClose
        self.fetchEndReason = endReason
    }

    /// Keystrokes, as the bytes an xterm sends.
    public func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        onSend(bytes)
    }

    public func resize(rows: Int, cols: Int) {
        guard rows > 0, cols > 0, size.map({ $0 != (rows, cols) }) ?? true else { return }
        size = (rows, cols)
        onResize(rows, cols)
    }

    /// Ends the shell and everything running in it.
    public func close() {
        onClose()
    }

    /// Why the shell ended ("The shell exited", "Terminal unavailable: …"),
    /// once `output` has finished; nil when the host gave no reason.
    public func endReason() async -> String? {
        await fetchEndReason()
    }

    public nonisolated static func reason(in text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("["), line.hasSuffix("]"), line.count > 2 else { return nil }
        return String(line.dropFirst().dropLast())
    }
}

public enum GuestTerminalError: Error, CustomStringConvertible {
    case unavailable
    case channelFailed

    public var description: String {
        switch self {
        case .unavailable:
            "this host offers no terminal: it needs a JetKVM whose host runs OS Services with its terminal on, or an RDP host running rdpty"
        case .channelFailed:
            "couldn't open a terminal channel"
        }
    }
}
