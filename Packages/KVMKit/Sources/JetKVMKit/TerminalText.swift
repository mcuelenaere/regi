// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import SwiftTerm

/// A terminal emulator's state read as text, the way a person reads it:
/// what's on screen, and what was printed since a point in the scrollback.
/// Reads go through copied snapshots (a `TerminalView`'s
/// `terminalContentSnapshot`, or a `Terminal`'s `contentSnapshot`), whose
/// rows keep their number when old lines are trimmed, so a mark stays valid
/// while output keeps coming.
public enum TerminalText {
    public typealias Snapshot = (TerminalContentRegion, Terminal.BufferKind) -> TerminalContentSnapshot?

    /// The visible screen, top to bottom, trailing spaces removed.
    public static func screen(_ snapshot: Snapshot) -> [String] {
        snapshot(.history(maximumScrollbackRows: -1), .active)?.rows.map { rstrip($0.text) } ?? []
    }

    /// The cursor's line: where output printed after this point starts.
    /// Always counted in the normal buffer, whose rows the scrollback keeps:
    /// while a full-screen program runs, that is where it was started.
    public static func mark(_ snapshot: Snapshot) -> Int {
        snapshot(.history(maximumScrollbackRows: -1), .normal)?.cursorRow ?? 0
    }

    /// Lines from `since` (a `mark`; 0 for all that's kept) to the end, with
    /// lines the terminal wrapped joined back up and trailing blank lines
    /// dropped. On the alternate screen (less, vim, top) there is no
    /// scrollback: the screen.
    public static func output(_ snapshot: Snapshot, since: Int) -> [String] {
        if snapshot(.history(maximumScrollbackRows: -1), .active)?.bufferKind == .alt {
            return trimmed(screen(snapshot))
        }
        guard let copy = snapshot(.rows(max(since, 0)..<Int.max), .normal) else { return [] }
        var lines: [String] = []
        for row in copy.rows {
            if row.isWrapped, !lines.isEmpty {
                lines[lines.count - 1] += row.text
            } else {
                lines.append(row.text)
            }
        }
        return trimmed(lines.map(rstrip))
    }

    /// Without the trailing spaces a program printed (a prompt's): they
    /// only get in the way of matching.
    private static func rstrip(_ line: String) -> String {
        String(line.reversed().drop { $0 == " " }.reversed())
    }

    private static func trimmed(_ lines: [String]) -> [String] {
        Array(lines.reversed().drop { $0.isEmpty }.reversed())
    }
}
