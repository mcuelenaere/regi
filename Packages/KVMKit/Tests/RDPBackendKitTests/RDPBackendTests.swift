// SPDX-License-Identifier: AGPL-3.0-or-later

import CoreVideo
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

    func testEntraTokensAuthorityAllowlist() throws {
        XCTAssertEqual(
            try EntraTokens.validatedAuthority("https://login.microsoftonline.com/common///"),
            "https://login.microsoftonline.com/common"
        )
        XCTAssertEqual(
            try EntraTokens.validatedAuthority("https://login.microsoftonline.us/tenant-id"),
            "https://login.microsoftonline.us/tenant-id"
        )
        XCTAssertThrowsError(try EntraTokens.validatedAuthority("http://login.microsoftonline.com/common"))
        XCTAssertThrowsError(try EntraTokens.validatedAuthority("https://evil.example.com/common"))
        XCTAssertThrowsError(try EntraTokens.validatedAuthority("https://login.microsoftonline.com.evil.com/common"))
        XCTAssertThrowsError(try EntraTokens.validatedAuthority("https://user@login.microsoftonline.com/common"))
        XCTAssertThrowsError(try EntraTokens.validatedAuthority("https://login.microsoftonline.com/common?foo=bar"))
    }

    func testFrameConverterForcesOpaqueAlphaAndCropsTopLeftBGRA() throws {
        var srcBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            6,
            6,
            kCVPixelFormatType_32BGRA,
            nil,
            &srcBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(srcBuffer)

        CVPixelBufferLockBaseAddress(pb, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb))
        let stride = CVPixelBufferGetBytesPerRow(pb)
        for row in 0 ..< 6 {
            let ptr = base.advanced(by: row * stride).assumingMemoryBound(to: UInt32.self)
            for col in 0 ..< 6 {
                // Zero alpha in source; distinct color in top-left 4x3 vs padding.
                ptr[col] = (row < 3 && col < 4) ? 0x0011_2233 : 0x00AA_BBCC
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let presenter = VideoFramePresenter()
        let mapper = RDPPointerMapper()
        let converter = RDPFrameConverter()
        final class FrameBox: @unchecked Sendable { var frame: LocalVideoFrame? }
        let box = FrameBox()
        presenter.onFrame = { box.frame = $0 }

        converter.present(pixelBuffer: pb, frameWidth: 4, frameHeight: 3, to: presenter, pointerMapper: mapper)

        let frame = try XCTUnwrap(box.frame)
        XCTAssertEqual(frame.width, 4)
        XCTAssertEqual(frame.height, 3)

        CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
        let outBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame.pixelBuffer))
        let outStride = CVPixelBufferGetBytesPerRow(frame.pixelBuffer)
        for row in 0 ..< 3 {
            let ptr = outBase.advanced(by: row * outStride).assumingMemoryBound(to: UInt32.self)
            for col in 0 ..< 4 {
                XCTAssertEqual(ptr[col], 0xFF11_2233)
            }
        }
    }

    func testFrameConverterRendersPaddedNV12TopLeftRightSideUp() throws {
        var srcBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            16,
            16,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &srcBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(srcBuffer)

        // Paint top 4 rows bright (Y=255), middle 4 rows dark (Y=0), bottom 8 padding rows mid (Y=128), neutral chroma.
        CVPixelBufferLockBaseAddress(pb, [])
        let yBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pb, 0)).assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for row in 0 ..< 16 {
            let val: UInt8 = row < 4 ? 255 : (row < 8 ? 0 : 128)
            memset(yBase.advanced(by: row * yStride), Int32(val), 16)
        }
        let uvBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pb, 1)).assumingMemoryBound(to: UInt8.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        for row in 0 ..< 8 {
            memset(uvBase.advanced(by: row * uvStride), 128, 16)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let presenter = VideoFramePresenter()
        let mapper = RDPPointerMapper()
        let converter = RDPFrameConverter()
        final class FrameBox: @unchecked Sendable { var frame: LocalVideoFrame? }
        let box = FrameBox()
        presenter.onFrame = { box.frame = $0 }

        // Crop to top-left 10x8 (excluding bottom 8 rows of padding).
        converter.present(pixelBuffer: pb, frameWidth: 10, frameHeight: 8, to: presenter, pointerMapper: mapper)

        let frame = try XCTUnwrap(box.frame)
        XCTAssertEqual(frame.width, 10)
        XCTAssertEqual(frame.height, 8)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(frame.pixelBuffer))

        CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly) }
        let outBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame.pixelBuffer)).assumingMemoryBound(to: UInt8.self)
        let outStride = CVPixelBufferGetBytesPerRow(frame.pixelBuffer)

        // Row 1 (top bright band): BGRA near (255, 255, 255, 255).
        let topOffset = 1 * outStride + 2 * 4
        XCTAssertGreaterThan(outBase[topOffset], 230)
        XCTAssertGreaterThan(outBase[topOffset + 1], 230)
        XCTAssertGreaterThan(outBase[topOffset + 2], 230)
        XCTAssertEqual(outBase[topOffset + 3], 0xFF)

        // Row 6 (dark band, inside the 8-row cropped frame): BGRA near (0, 0, 0, 255).
        let bottomOffset = 6 * outStride + 2 * 4
        XCTAssertLessThan(outBase[bottomOffset], 25)
        XCTAssertLessThan(outBase[bottomOffset + 1], 25)
        XCTAssertLessThan(outBase[bottomOffset + 2], 25)
        XCTAssertEqual(outBase[bottomOffset + 3], 0xFF)
    }
}
