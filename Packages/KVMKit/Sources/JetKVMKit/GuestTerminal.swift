// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMWebRTC

/// One shell on the host, through OS Services' terminal: a `guest-terminal`
/// data channel (firmware `os_services_channels.go`). The shell is the host
/// user's own login shell on an xterm-256color terminal. Binary messages are
/// keystrokes one way and output the other; a text `{"rows":R,"cols":C}`
/// resizes; closing the channel ends the shell. A shell that ends gets a
/// text `"\r\n[reason]\r\n"` just before the KVM closes the channel.
@MainActor
public final class GuestTerminal {
    /// Raw terminal output, for an emulator. Ends when the shell does.
    public let output: AsyncStream<Data>

    private enum Input {
        case keys(Data)
        case resize(rows: Int, cols: Int)
    }

    private let channel: DataChannel
    private let input: AsyncStream<Input>.Continuation
    private var size: (rows: Int, cols: Int)?

    init(channel: DataChannel) {
        self.channel = channel
        output = channel.binaryMessages
        let (stream, input) = AsyncStream.makeStream(of: Input.self)
        self.input = input
        // One sender, so keystrokes and resizes reach the shell in order.
        Task { [channel] in
            for await item in stream {
                switch item {
                case .keys(let data):
                    _ = await channel.send(data, isBinary: true, highWaterMark: 64 << 10)
                case .resize(let rows, let cols):
                    _ = await channel.send(Data(#"{"rows":\#(rows),"cols":\#(cols)}"#.utf8), isBinary: false, highWaterMark: 64 << 10)
                }
            }
        }
    }

    /// Keystrokes, as the bytes an xterm sends.
    public func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        input.yield(.keys(bytes))
    }

    public func resize(rows: Int, cols: Int) {
        guard rows > 0, cols > 0, size.map({ $0 != (rows, cols) }) ?? true else { return }
        size = (rows, cols)
        input.yield(.resize(rows: rows, cols: cols))
    }

    /// Ends the shell and everything running in it.
    public func close() {
        input.finish()
        channel.close()
    }

    /// Why the shell ended ("The shell exited", "Terminal unavailable: …"),
    /// once `output` has finished; nil when the KVM gave no reason.
    public func endReason() async -> String? {
        var reason: String?
        for await text in channel.textMessages {
            reason = Self.reason(in: text) ?? reason
        }
        return reason
    }

    nonisolated static func reason(in text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix("["), line.hasSuffix("]"), line.count > 2 else { return nil }
        return String(line.dropFirst().dropLast())
    }
}

extension JetKVMBackend {
    /// True while the host's OS Services sender offers shells.
    public var canOpenGuestTerminal: Bool {
        rpcReady && videoState?.guestTerminal == true
    }

    /// A new shell on the host. The host runs at most four at a time (the
    /// browser's included); past that the KVM ends the new one at once,
    /// with a reason.
    public func openGuestTerminal() async throws -> GuestTerminal {
        guard canOpenGuestTerminal, let webrtc else { throw GuestTerminalError.unavailable }
        guard let channel = await webrtc.openDataChannel(label: "guest-terminal") else {
            throw GuestTerminalError.channelFailed
        }
        return GuestTerminal(channel: channel)
    }
}

public enum GuestTerminalError: Error, CustomStringConvertible {
    case unavailable
    case channelFailed

    public var description: String {
        switch self {
        case .unavailable: "this host offers no terminal: it needs a JetKVM whose host runs OS Services with its terminal on"
        case .channelFailed: "couldn't open a terminal channel"
        }
    }
}
