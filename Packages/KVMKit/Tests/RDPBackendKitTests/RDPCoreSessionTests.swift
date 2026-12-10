// SPDX-License-Identifier: AGPL-3.0-or-later

import XCTest
@testable import RDPBackendKit

final class RDPCoreSessionTests: XCTestCase {
    /// Links the Rust core and crosses its C interface both ways without a
    /// network: a .rdp file without an address is refused on the calling
    /// thread, with the reason.
    func testRefusesRDPFileWithoutAddress() throws {
        final class States: @unchecked Sendable { var all: [RDPCoreSession.State] = [] }
        let states = States()
        let session = RDPCoreSession(
            rdpFile: "screen mode id:i:1\n",
            username: "user",
            password: "secret",
            width: 800,
            height: 600,
            handlers: .init(state: { states.all.append($0) }, frame: { _, _, _ in }, clipboardText: { _ in }, token: { _ in nil })
        )
        XCTAssertNil(session)
        guard case .disconnected(let reason)? = states.all.first, states.all.count == 1 else {
            return XCTFail("expected one disconnected state, got \(states.all)")
        }
        XCTAssertTrue(try XCTUnwrap(reason).contains("server address"), reason ?? "")
    }
}
