// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMCore
import SwiftTerm
import XCTest
@testable import JetKVMKit

final class TerminalKeysTests: XCTestCase {
    private func bytes(_ chord: String, app: Bool = false) throws -> [UInt8] {
        try TerminalKeys.bytes(for: chord, applicationCursor: app)
    }

    func testXtermBytes() throws {
        XCTAssertEqual(try bytes("enter"), [0x0D])
        XCTAssertEqual(try bytes("ctrl+c"), [0x03])
        XCTAssertEqual(try bytes("ctrl+d"), [0x04])
        XCTAssertEqual(try bytes("esc"), [0x1B])
        XCTAssertEqual(try bytes("backspace"), [0x7F])
        XCTAssertEqual(try bytes("q"), Array("q".utf8))
        XCTAssertEqual(try bytes("?"), Array("?".utf8))
        XCTAssertEqual(try bytes("shift+tab"), Array("\u{1B}[Z".utf8))
        XCTAssertEqual(try bytes("alt+b"), [0x1B, UInt8(ascii: "b")])
        XCTAssertEqual(try bytes("up"), Array("\u{1B}[A".utf8))
        XCTAssertEqual(try bytes("up", app: true), Array("\u{1B}OA".utf8))
        XCTAssertEqual(try bytes("f5"), Array("\u{1B}[15~".utf8))
        XCTAssertEqual(try bytes("pagedown"), Array("\u{1B}[6~".utf8))
    }

    func testChordsWithoutTerminalMeaningThrow() {
        XCTAssertThrowsError(try bytes("cmd+c"))
        XCTAssertThrowsError(try bytes("ctrl+up"))
        XCTAssertThrowsError(try bytes("shift"))
        XCTAssertThrowsError(try bytes("nosuchkey"))
    }
}

final class TerminalTextTests: XCTestCase {
    private final class Sink: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private let sink = Sink()

    private func terminal(cols: Int = 40, rows: Int = 5, scrollback: Int = 500) -> Terminal {
        Terminal(delegate: sink, options: TerminalOptions(cols: cols, rows: rows, scrollback: scrollback))
    }

    private func feed(_ t: Terminal, _ text: String) { t.feed(text: text) }
    private func copy(_ t: Terminal) -> TerminalText.Snapshot { { t.contentSnapshot(region: $0, buffer: $1) } }

    func testColouredPromptAndCarriageReturnOverwrite() {
        let t = terminal()
        feed(t, "\u{1B}]0;title\u{07}\u{1B}[1;32muser@host\u{1B}[0m % ")
        let mark = TerminalText.mark(copy(t))
        feed(t, "make\r\n 10%\r 50%\r100% done\r\nab\u{08}c\r\n\u{1B}[1;32muser@host\u{1B}[0m % ")
        XCTAssertEqual(TerminalText.output(copy(t), since: mark),
                       ["user@host % make", "100% done", "ac", "user@host %"])
    }

    func testOutputSinceMarkSurvivesScrollAndTrimmedScrollback() {
        let t = terminal(rows: 5, scrollback: 20)
        feed(t, "$ ")
        feed(t, (0..<10).map { "old \($0)" }.joined(separator: "\r\n") + "\r\n$ ")
        let mark = TerminalText.mark(copy(t))
        feed(t, "seq\r\n" + (1...8).map(String.init).joined(separator: "\r\n") + "\r\n$ ")
        XCTAssertEqual(TerminalText.output(copy(t), since: mark), ["$ seq"] + (1...8).map(String.init) + ["$"])
        XCTAssertEqual(TerminalText.screen(copy(t)).last, "$")

        // Enough output to trim the scrollback past the mark: what is left.
        feed(t, (0..<40).map { "x\($0)" }.joined(separator: "\r\n"))
        XCTAssertEqual(TerminalText.output(copy(t), since: mark).last, "x39")
    }

    func testWrappedLinesJoinBackUp() {
        let t = terminal(cols: 10)
        let mark = TerminalText.mark(copy(t))
        feed(t, "0123456789abcdefghij-end\r\nnext")
        XCTAssertEqual(TerminalText.output(copy(t), since: mark), ["0123456789abcdefghij-end", "next"])
    }

    func testAlternateScreenReadsAsTheScreen() {
        let t = terminal()
        feed(t, "$ less file\r\n")
        let mark = TerminalText.mark(copy(t))
        feed(t, "\u{1B}[?1049h\u{1B}[H\u{1B}[2Jpage one\r\n(END)")
        XCTAssertEqual(TerminalText.output(copy(t), since: mark), ["page one", "(END)"])
        feed(t, "\u{1B}[?1049l")
        XCTAssertEqual(TerminalText.screen(copy(t)).first, "$ less file")
    }

    /// A mark taken while a pager is up still finds what follows it.
    func testMarkTakenOnTheAlternateScreenCountsInTheScrollback() {
        let t = terminal(rows: 10)
        feed(t, (0..<30).map { "old \($0)" }.joined(separator: "\r\n") + "\r\n$ man ls\r\n")
        feed(t, "\u{1B}[?1049h\u{1B}[H\u{1B}[2JLS(1)\r\n\r\nNAME")
        let mark = TerminalText.mark(copy(t))
        feed(t, "\u{1B}[?1049l$ echo rc=$?\r\nrc=0\r\n$ ")
        XCTAssertEqual(TerminalText.output(copy(t), since: mark), ["$ echo rc=$?", "rc=0", "$"])
    }

    func testEndReason() {
        XCTAssertEqual(GuestTerminal.reason(in: "\r\n[The shell exited]\r\n"), "The shell exited")
        XCTAssertNil(GuestTerminal.reason(in: "{\"rows\":1}"))
    }
}

final class VideoStateOSServicesTests: XCTestCase {
    /// As `os_services.go` sends it, with members Regi doesn't read.
    func testDecodesTheOSServicesStatus() throws {
        let json = #"""
        {"ready":true,"streaming":1,"width":1920,"height":1080,"fps":60,"source":"physical",
         "osServices":{"enabled":true,"sender":{"version":"0.4.2","displays":["Built-in"]},"connected":true,
                       "video":false,"videoRegistered":false,"clipboard":true,"approvalPending":false,"fingerprint":"AB:CD"},
         "guestTerminal":true}
        """#
        let state = try JSONDecoder().decode(VideoState.self, from: Data(json.utf8))
        XCTAssertEqual(state.source, "physical")
        XCTAssertEqual(state.osServices?.connected, true)
        XCTAssertEqual(state.osServices?.sender?.version, "0.4.2")
    }

    func testAPartialStatusStillDecodes() throws {
        let json = #"{"ready":true,"streaming":1,"width":1,"height":1,"fps":1,"osServices":{"enabled":true}}"#
        let state = try JSONDecoder().decode(VideoState.self, from: Data(json.utf8))
        XCTAssertEqual(state.osServices?.enabled, true)
        XCTAssertNil(state.osServices?.connected)
    }
}
