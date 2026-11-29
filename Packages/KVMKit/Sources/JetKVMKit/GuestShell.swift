// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMWebRTC
import OSLog

private let log = Logger(subsystem: "app.regi.mac", category: "guest-shell")

/// One command's output and exit status, from `JetKVMBackend.runGuestShell`.
public struct GuestShellResult: Sendable, Equatable {
    /// stdout and stderr together (a terminal merges them), escape
    /// sequences and carriage returns removed.
    public let output: String
    public let status: Int
}

public struct GuestShellError: Error, CustomStringConvertible {
    public let description: String
    /// What the shell printed before it failed, cleaned like `output`.
    public let output: String
    public init(_ description: String, output: String = "") {
        self.description = description
        self.output = output
    }
}

/// One command typed into an OS Services shell, and how to find its output
/// in what the shell prints back.
///
/// The host's shell is the user's interactive login shell (bash, zsh,
/// fish, …) on a terminal that echoes what we type, prints prompts and
/// colours. So the command runs under `sh -c`, base64-encoded so it needs
/// no quoting, and `sh` prints a begin and an end marker around its output.
/// The markers are built by `printf "__REGI_%s_B__" id`, so the echoed line
/// (which has `%s`) never matches them; only the output does. stdin is
/// /dev/null, so a command that reads it ends instead of hanging.
struct GuestShellCommand {
    let id: String
    /// What to type, Enter included.
    let line: String

    init(_ command: String, id: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")) {
        self.id = id
        let script = Data(command.utf8).base64EncodedString()
        // ponytail: one typed line; a plain `sh` without line editing caps it
        // at the tty's canonical limit (1 KiB on macOS). bash/zsh/fish don't.
        line = #"sh -c 'printf "\n__REGI_%s_B__\n" \#(id); sh -c "$(printf %s \#(script) | base64 --decode)" </dev/null; printf "\n__REGI_%s_E_%s__\n" \#(id) "$?"'"# + "\r"
    }

    /// The command's output and status once the end marker has arrived in
    /// `printed` (everything the shell printed so far), else nil.
    func result(in printed: String) -> GuestShellResult? {
        let text = Self.clean(printed)
        guard let begin = text.range(of: "__REGI_\(id)_B__\n"),
              let end = text.range(of: #"\n__REGI_\#(id)_E_(-?\d+)__"#, options: .regularExpression,
                                   range: begin.upperBound..<text.endIndex) else { return nil }
        let marker = text[end]
        let status = Int(marker.dropFirst("\n__REGI_\(id)_E_".count).dropLast(2)) ?? -1
        return GuestShellResult(output: String(text[begin.upperBound..<end.lowerBound]), status: status)
    }

    /// Terminal output as plain text: escape sequences (colours, cursor
    /// moves, titles, mode switches) and carriage returns removed.
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: escapes, with: "", options: .regularExpression)
    }

    /// OSC (ended by BEL or ESC \), CSI, charset selection, any other
    /// two-byte escape, and CR.
    private static let escapes = #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)?|\x1B\[[0-?]*[ -/]*[@-~]|\x1B[()*+][0-9A-Za-z]|\x1B[0-_]|\r"#
}

extension JetKVMBackend {
    /// More output than this fails the command rather than growing forever.
    static let guestShellMaxOutput = 4 << 20

    /// True while the host's OS Services sender offers shells.
    public var canRunGuestShell: Bool {
        rpcReady && videoState?.guestTerminal == true
    }

    /// Run `command` in a new shell on the host and return what it printed
    /// and its exit status. The shell is the host user's own, on a
    /// `guest-terminal` channel, and ends when this returns; nothing (the
    /// working directory, variables) carries over to the next command.
    public func runGuestShell(_ command: String, timeout: Duration) async throws -> GuestShellResult {
        guard canRunGuestShell, let webrtc else {
            throw GuestShellError("this host's OS Services offers no shell")
        }
        if videoState?.guestClipboard?.os == "windows" {
            throw GuestShellError("shell commands need a macOS or Linux host; this one runs Windows")
        }
        guard let channel = await webrtc.openDataChannel(label: "guest-terminal") else {
            throw GuestShellError("couldn't open a terminal channel")
        }
        defer { channel.close() }
        let command = GuestShellCommand(command)
        let deadline = ContinuousClock.now + timeout
        let timedOut = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            channel.close()
        }
        defer { timedOut.cancel() }

        // Wide, so `ps` and friends don't cut lines at 80 columns.
        _ = await channel.send(Data(#"{"rows":50,"cols":250}"#.utf8), isBinary: false, highWaterMark: 64 << 10)
        var printed = Data()
        let endMarker = Data("__REGI_\(command.id)_E_".utf8)
        var typed = false
        // Typed once the shell has printed something (its prompt): a shell
        // still starting up may throw typeahead away.
        let typeAnyway = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            _ = await channel.send(Data(command.line.utf8), isBinary: true, highWaterMark: 64 << 10)
        }
        defer { typeAnyway.cancel() }
        for await chunk in channel.binaryMessages {
            printed.append(chunk)
            if !typed {
                typed = true
                typeAnyway.cancel()
                _ = await channel.send(Data(command.line.utf8), isBinary: true, highWaterMark: 64 << 10)
            }
            // Parse only once the end marker's bytes are in, rather than
            // cleaning the whole output again for every chunk.
            let tail = max(0, printed.count - chunk.count - endMarker.count)
            if printed[printed.startIndex + tail..<printed.endIndex].range(of: endMarker) != nil,
               let result = command.result(in: String(decoding: printed, as: UTF8.self)) { return result }
            if printed.count > Self.guestShellMaxOutput {
                throw GuestShellError("the command printed more than \(Self.guestShellMaxOutput >> 20) MiB",
                                      output: partial(printed, command))
            }
        }
        // The channel closed: the timeout, or the KVM ended the shell and
        // said why on a text message first.
        var reason: String?
        for await text in channel.textMessages {
            reason = text.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: ["[", "]"])
        }
        try Task.checkCancellation()
        let output = partial(printed, command)
        if ContinuousClock.now >= deadline {
            log.notice("guest shell timed out")
            throw GuestShellError("the command didn't finish within \(timeout)", output: output)
        }
        // "Busy": the sender already runs its four shells.
        throw GuestShellError("the shell ended: \(reason ?? "the channel closed")", output: output)
    }

    /// What the command printed so far, after its begin marker.
    private func partial(_ printed: Data, _ command: GuestShellCommand) -> String {
        let text = GuestShellCommand.clean(String(decoding: printed, as: UTF8.self))
        guard let begin = text.range(of: "__REGI_\(command.id)_B__\n") else { return "" }
        return String(text[begin.upperBound...])
    }
}
