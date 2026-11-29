// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import XCTest
@testable import JetKVMKit

final class GuestShellCommandTests: XCTestCase {
    private let command = GuestShellCommand("ls --color", id: "abc123")

    /// A zsh session: prompt with colours and a title, our typed line echoed
    /// back, coloured output with CRLF, then the end marker and a new prompt.
    func testFindsOutputBetweenMarkersInAColouredTranscript() throws {
        let echo = command.line.replacingOccurrences(of: "\r", with: "\r\n")
        let printed = "\u{1B}]0;user@host:~\u{07}\u{1B}[1;32muser@host\u{1B}[0m % " + echo
            + "\r\n__REGI_abc123_B__\r\n"
            + "\u{1B}[01;34mDesktop\u{1B}[0m\r\nnotes.txt\r\n"
            + "\r\n__REGI_abc123_E_0__\r\n\u{1B}[?2004huser@host % "
        let result = try XCTUnwrap(command.result(in: printed))
        XCTAssertEqual(result, GuestShellResult(output: "Desktop\nnotes.txt\n", status: 0))
    }

    /// The echoed command has the markers' printf formats, not the markers.
    func testEchoAloneIsNotAResult() {
        XCTAssertNil(command.result(in: command.line + "\r\n"))
        XCTAssertNil(command.result(in: "__REGI_abc123_B__\r\npartial out"))
    }

    func testOutputWithoutTrailingNewlineAndFailingStatus() {
        let printed = "__REGI_abc123_B__\r\nno such file\r\n__REGI_abc123_E_127__\r\n"
        XCTAssertEqual(command.result(in: printed), GuestShellResult(output: "no such file", status: 127))
    }

    func testTypedLineDecodesToTheCommand() throws {
        let after = try XCTUnwrap(command.line.range(of: "printf %s ")).upperBound
        let encoded = command.line[after...].prefix { $0 != " " }
        XCTAssertEqual(Data(base64Encoded: String(encoded)).map { String(decoding: $0, as: UTF8.self) }, "ls --color")
        XCTAssertTrue(command.line.hasSuffix("\r"))
        XCTAssertFalse(command.line.contains("__REGI_abc123_"))
    }
}
