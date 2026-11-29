// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMCore

/// Key chords as the bytes an xterm sends for them, for typing into a host
/// terminal by name: the same names `KeyNames.chord` takes ("enter",
/// "ctrl+c", "alt+b", "shift+tab", "up", "f5").
public enum TerminalKeys {
    public enum Failure: Error, CustomStringConvertible {
        case noTerminalMeaning(String)

        public var description: String {
            switch self {
            case .noTerminalMeaning(let chord): "\"\(chord)\" has no meaning in a terminal"
            }
        }
    }

    /// `applicationCursor`: the program asked for application cursor keys
    /// (vim, less), which turns the arrows, Home and End into ESC O forms.
    public static func bytes(for text: String, applicationCursor: Bool = false) throws -> [UInt8] {
        let chord = try KeyNames.chord(text)
        guard let key = chord.key else { throw Failure.noTerminalMeaning(text) }
        let has = { (codes: [UInt16]) in chord.modifiers.contains { codes.contains($0) } }
        let ctrl = has([0x3B, 0x3E]), alt = has([0x3A, 0x3D]), shift = has([0x38, 0x3C])
        guard !has([0x37, 0x36]) else { throw Failure.noTerminalMeaning(text) }

        var bytes: [UInt8]
        if key == 0x30, shift {
            bytes = Array("\u{1B}[Z".utf8)   // back-tab
        } else if let sequence = special[key] {
            guard !ctrl, !shift else { throw Failure.noTerminalMeaning(text) }
            let cursor = applicationCursor ? applicationCursorKeys[key] : nil
            bytes = Array((cursor ?? sequence).utf8)
        } else if let character = KeyNames.character(for: key, shift: shift), let ascii = character.asciiValue {
            if ctrl {
                guard let control = control(ascii) else { throw Failure.noTerminalMeaning(text) }
                bytes = [control]
            } else {
                bytes = [ascii]
            }
        } else {
            throw Failure.noTerminalMeaning(text)
        }
        return alt ? [0x1B] + bytes : bytes
    }

    /// Ctrl with a character: the C0 control code an xterm sends.
    private static func control(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): ascii - 0x60
        case UInt8(ascii: "@"), UInt8(ascii: "2"), UInt8(ascii: " "): 0x00
        case UInt8(ascii: "["), UInt8(ascii: "3"): 0x1B
        case UInt8(ascii: "\\"), UInt8(ascii: "4"): 0x1C
        case UInt8(ascii: "]"), UInt8(ascii: "5"): 0x1D
        case UInt8(ascii: "^"), UInt8(ascii: "6"): 0x1E
        case UInt8(ascii: "_"), UInt8(ascii: "-"), UInt8(ascii: "/"), UInt8(ascii: "7"): 0x1F
        case UInt8(ascii: "?"), UInt8(ascii: "8"): 0x7F
        default: nil
        }
    }

    /// Keys that type no character, by `kVK` code.
    private static let special: [UInt16: String] = [
        0x24: "\r", 0x30: "\t", 0x33: "\u{7F}", 0x35: "\u{1B}",
        0x75: "\u{1B}[3~", 0x72: "\u{1B}[2~", 0x74: "\u{1B}[5~", 0x79: "\u{1B}[6~",
        0x73: "\u{1B}[H", 0x77: "\u{1B}[F",
        0x7E: "\u{1B}[A", 0x7D: "\u{1B}[B", 0x7C: "\u{1B}[C", 0x7B: "\u{1B}[D",
        0x7A: "\u{1B}OP", 0x78: "\u{1B}OQ", 0x63: "\u{1B}OR", 0x76: "\u{1B}OS",
        0x60: "\u{1B}[15~", 0x61: "\u{1B}[17~", 0x62: "\u{1B}[18~", 0x64: "\u{1B}[19~",
        0x65: "\u{1B}[20~", 0x6D: "\u{1B}[21~", 0x67: "\u{1B}[23~", 0x6F: "\u{1B}[24~",
    ]

    private static let applicationCursorKeys: [UInt16: String] = [
        0x7E: "\u{1B}OA", 0x7D: "\u{1B}OB", 0x7C: "\u{1B}OC", 0x7B: "\u{1B}OD",
        0x73: "\u{1B}OH", 0x77: "\u{1B}OF",
    ]
}
