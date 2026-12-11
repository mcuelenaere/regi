// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMCore
import KVMWebRTC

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
        return Self.makeGuestTerminal(channel: channel)
    }

    /// Bridges an OS Services `guest-terminal` WebRTC data channel (firmware
    /// `os_services_channels.go`) onto `GuestTerminal`. Binary messages carry
    /// keystrokes and output; text `{"rows":R,"cols":C}` resizes; closing the
    /// channel ends the shell; a trailing `"\r\n[reason]\r\n"` text message
    /// explains why it ended.
    private static func makeGuestTerminal(channel: DataChannel) -> GuestTerminal {
        enum Input {
            case keys(Data)
            case resize(rows: Int, cols: Int)
        }
        let (stream, input) = AsyncStream.makeStream(of: Input.self)
        // One sender, so keystrokes and resizes reach the shell in order.
        Task { [channel] in
            for await item in stream {
                switch item {
                case .keys(let data):
                    _ = await channel.send(data, isBinary: true, highWaterMark: 64 << 10)
                case .resize(let rows, let cols):
                    _ = await channel.send(
                        Data(#"{"rows":\#(rows),"cols":\#(cols)}"#.utf8),
                        isBinary: false,
                        highWaterMark: 64 << 10
                    )
                }
            }
        }
        return GuestTerminal(
            output: channel.binaryMessages,
            onSend: { input.yield(.keys($0)) },
            onResize: { rows, cols in input.yield(.resize(rows: rows, cols: cols)) },
            onClose: {
                input.finish()
                channel.close()
            },
            endReason: {
                var reason: String?
                for await text in channel.textMessages {
                    reason = GuestTerminal.reason(in: text) ?? reason
                }
                return reason
            }
        )
    }
}
