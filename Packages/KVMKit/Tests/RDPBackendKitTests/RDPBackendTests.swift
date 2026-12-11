// SPDX-License-Identifier: AGPL-3.0-or-later

import KVMCore
import RDPKit
import XCTest
@testable import RDPBackendKit

final class RDPBackendTests: XCTestCase {
    @MainActor
    func testRefusesRDPFileWithoutAddress() async {
        let backend = RDPBackend()
        let endpoint = DeviceEndpoint(
            host: "",
            port: 3389,
            kind: .rdp,
            username: "user",
            connectionFile: "screen mode id:i:1\n"
        )
        await backend.connect(endpoint: endpoint, password: "secret")
        guard case .failed(let reason) = backend.state else {
            return XCTFail("expected .failed state, got \(backend.state)")
        }
        XCTAssertTrue(reason.contains("server address"), reason)
    }

    func testPointerScalesToFrameAndPressesOnlyChangedButtons() {
        let mapper = RDPPointerMapper()
        // Ignored before the first frame establishes a desktop size.
        XCTAssertTrue(mapper.pointer(normalizedX: 100, normalizedY: 100, buttons: .left).isEmpty)

        mapper.setFrameSize(width: 1280, height: 800)

        XCTAssertEqual(
            mapper.pointer(normalizedX: 32767, normalizedY: 16384, buttons: .left),
            [
                .pointerMove(x: 1279, y: 399),
                .pointerButton(button: .left, isDown: true, x: 1279, y: 399),
            ]
        )

        XCTAssertEqual(
            mapper.pointer(normalizedX: 0, normalizedY: 0, buttons: .right),
            [
                .pointerMove(x: 0, y: 0),
                .pointerButton(button: .left, isDown: false, x: 0, y: 0),
                .pointerButton(button: .right, isDown: true, x: 0, y: 0),
            ]
        )

        XCTAssertEqual(
            mapper.wheel(vertical: -2, horizontal: 0),
            [
                .verticalWheel(rotation: -120, x: 0, y: 0),
                .verticalWheel(rotation: -120, x: 0, y: 0),
            ]
        )

        // Wheel caps at 8 notches and does not trap on Int8.min.
        let maxDown = mapper.wheel(vertical: Int8.min, horizontal: 10)
        XCTAssertEqual(maxDown.count, 16)
        XCTAssertEqual(Array(maxDown.prefix(8)), Array(repeating: .verticalWheel(rotation: -120, x: 0, y: 0), count: 8))
        XCTAssertEqual(Array(maxDown.suffix(8)), Array(repeating: .horizontalWheel(rotation: 120, x: 0, y: 0), count: 8))
    }

    func testClipboardTextCrossesWithEachSidesLineEndings() {
        XCTAssertEqual(RDPClipboardText.toWindows("a\nb\r\nc"), "a\r\nb\r\nc")
        XCTAssertEqual(RDPClipboardText.fromWindows("x\r\ny\0"), "x\ny")
        XCTAssertEqual(RDPClipboardText.fromWindows("café\r\n日本語\r\nline 3"), "café\n日本語\nline 3")
    }

    func testAuthFailuresPromptForPasswordInsteadOfRetrying() {
        XCTAssertEqual(RDPBackend.terminalState(for: .credentialsRequired, reason: "missing"), .awaitingPassword)
        XCTAssertEqual(RDPBackend.terminalState(for: .credSSPClosedAfterCredentials, reason: "closed"), .awaitingPassword)
        XCTAssertEqual(RDPBackend.terminalState(for: .credSSP(status: .logonFailure), reason: "bad creds"), .awaitingPassword)
        XCTAssertEqual(RDPBackend.terminalState(for: .credSSP(status: .wrongPassword), reason: "wrong"), .awaitingPassword)
        XCTAssertEqual(RDPBackend.terminalState(for: .credSSP(status: .noSuchUser), reason: "unknown"), .awaitingPassword)

        // Account lockout and access denial are terminal failures, not password prompts or reconnect loops.
        XCTAssertEqual(
            RDPBackend.terminalState(for: .credSSP(status: .accountLockedOut), reason: "locked out"),
            .failed("locked out")
        )
        XCTAssertEqual(
            RDPBackend.terminalState(for: .earlyUserAuthorizationDenied, reason: "denied"),
            .failed("denied")
        )

        // Transient network drops remain eligible for auto-reconnect after a live session.
        XCTAssertNil(RDPBackend.terminalState(for: .connectionLost, reason: "reset"))
        XCTAssertNil(RDPBackend.terminalState(for: .timedOut, reason: "timeout"))
    }

    func testClampedDesktopSizeEnforcesEvenWidthAndBounds() {
        let odd = RDPBackend.clampedDesktopSize(width: 1441, height: 901)
        XCTAssertEqual(odd.width, 1440)
        XCTAssertEqual(odd.height, 901)

        let small = RDPBackend.clampedDesktopSize(width: 50, height: 100)
        XCTAssertEqual(small.width, 200)
        XCTAssertEqual(small.height, 200)

        let huge = RDPBackend.clampedDesktopSize(width: 12000, height: 10000)
        XCTAssertEqual(huge.width, 8192)
        XCTAssertEqual(huge.height, 8192)
    }

    func testRemoteCursorConversionAndCodecDisplayNames() {
        XCTAssertEqual(RDPBackend.remoteCursor(for: .hidden), .hidden)
        XCTAssertEqual(RDPBackend.remoteCursor(for: .systemDefault), .systemDefault)
        XCTAssertNil(RDPBackend.remoteCursor(for: .position(RDPRemotePoint(x: 10, y: 20))))

        // 2x2 32-bpp premultiplied alpha pointer without AND mask.
        let xor = Data([
            0x00, 0x00, 0xFF, 0xFF, 0x00, 0xFF, 0x00, 0xFF,
            0xFF, 0x00, 0x00, 0xFF, 0x00, 0x00, 0x00, 0x00,
        ])
        let img = RDPRemotePointerImage(
            cacheIndex: 0,
            hotSpot: RDPRemotePoint(x: 1, y: 1),
            width: 2,
            height: 2,
            xorBitsPerPixel: 32,
            xorMaskData: xor,
            andMaskData: Data()
        )
        guard case let .rgba(width, height, bytesPerRow, pixels, hotSpotX, hotSpotY) = RDPBackend.remoteCursor(for: .image(img)) else {
            return XCTFail("expected .rgba cursor")
        }
        XCTAssertEqual(width, 2)
        XCTAssertEqual(height, 2)
        XCTAssertEqual(bytesPerRow, 8)
        XCTAssertEqual(pixels.count, 16)
        XCTAssertEqual(hotSpotX, 1)
        XCTAssertEqual(hotSpotY, 1)

        XCTAssertEqual(RDPBackend.codecDisplayName("avc444v2"), "H.264 (AVC444v2)")
        XCTAssertEqual(RDPBackend.codecDisplayName("avc420"), "H.264 (AVC420)")
        XCTAssertEqual(RDPBackend.codecDisplayName("remotefx"), "RemoteFX")
    }
}
