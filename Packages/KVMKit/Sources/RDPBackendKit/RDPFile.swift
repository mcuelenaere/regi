// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation

/// The little Regi reads from a .rdp file itself: the server address, to name
/// the host. The core reads the rest.
public enum RDPFile {
    /// The file's text. Windows writes .rdp files as UTF-16 with a byte-order
    /// mark; other tools write UTF-8.
    public static func text(of data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    /// The `full address` line's host and port (3389 when it names none).
    public static func address(in text: String) -> (host: String, port: Int)? {
        guard let value = value(of: "full address", in: text), !value.isEmpty else { return nil }
        if let colon = value.lastIndex(of: ":"), let port = Int(value[value.index(after: colon)...]) {
            return (String(value[..<colon]), port)
        }
        return (value, 3389)
    }

    /// The value of a `name:type:value` line.
    static func value(of name: String, in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == name {
                return parts[2].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}
