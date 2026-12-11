// SPDX-License-Identifier: AGPL-3.0-or-later

import XCTest
@testable import KVMCore

final class XTScancodeTests: XCTestCase {
    func testMapsMacKeysToSetOneScancodes() {
        let map = XTScancode.byVirtualKeyCode
        XCTAssertEqual(map[0x00], XTScancode(code: 0x1E, extended: false)) // A
        XCTAssertEqual(map[0x24], XTScancode(code: 0x1C, extended: false)) // Return
        XCTAssertEqual(map[0x37], XTScancode(code: 0x5B, extended: true))  // left Command → left GUI
        XCTAssertEqual(map[0x3D], XTScancode(code: 0x38, extended: true))  // right Option → AltGr
        XCTAssertEqual(map[0x7C], XTScancode(code: 0x4D, extended: true))  // right arrow
    }

    func testNoTwoKeysShareAScancode() {
        let codes = XTScancode.byVirtualKeyCode.values.map { "\($0.extended) \($0.code)" }
        XCTAssertEqual(Set(codes).count, codes.count)
    }
}
