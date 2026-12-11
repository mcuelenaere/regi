// SPDX-License-Identifier: AGPL-3.0-or-later

import XCTest
import RDPBackendKit

final class RDPFileTests: XCTestCase {
    /// Windows writes UTF-16 with a byte-order mark and CRLF lines.
    func testReadsAddressFromUTF16File() throws {
        let file = "screen mode id:i:1\r\nfull address:s:desktop.example.com:3390\r\n"
        let data = Data([0xFF, 0xFE]) + file.data(using: .utf16LittleEndian)!
        let text = try XCTUnwrap(RDPFile.text(of: data))
        let address = try XCTUnwrap(RDPFile.address(in: text))
        XCTAssertEqual(address.host, "desktop.example.com")
        XCTAssertEqual(address.port, 3390)
    }

    func testDefaultsPortAndSkipsUTF8ByteOrderMark() throws {
        let text = try XCTUnwrap(RDPFile.text(of: Data("\u{FEFF}full address:s:pc\n".utf8)))
        let address = try XCTUnwrap(RDPFile.address(in: text))
        XCTAssertEqual(address.host, "pc")
        XCTAssertEqual(address.port, 3389)
        XCTAssertNil(RDPFile.address(in: "screen mode id:i:1"))
    }
}
