// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import CoreVideo
import KVMCore
import RDPKit
import RDPKitAppKit
import RDPKitAVD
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

        // Normal server endings and server terminations must NOT trigger auto-reconnect.
        XCTAssertEqual(RDPBackend.terminalState(for: nil, remoteTermination: nil, reason: "done"), .idle)
        XCTAssertEqual(
            RDPBackend.terminalState(for: nil, remoteTermination: RDPRemoteTermination(errorInfo: 0x0000_000C), reason: "logoff"),
            .idle
        )
        XCTAssertEqual(
            RDPBackend.terminalState(for: nil, remoteTermination: RDPRemoteTermination(errorInfo: 0x0000_0005), reason: "replaced"),
            .kicked
        )
        XCTAssertEqual(
            RDPBackend.terminalState(for: nil, remoteTermination: RDPRemoteTermination(errorInfo: 0x0000_0001), reason: "admin"),
            .failed("admin")
        )
        XCTAssertEqual(
            RDPBackend.terminalState(for: .serverTermination(termination: RDPRemoteTermination(errorInfo: 0x0000_000A)), reason: "fresh"),
            .awaitingPassword
        )
        XCTAssertEqual(
            RDPBackend.terminalState(for: .serverTermination(termination: RDPRemoteTermination(errorInfo: 0x0000_0005)), reason: "replaced"),
            .kicked
        )
    }

    func testCertificateEvaluationEnforcesPinsAndSystemTrust() {
        let untrusted = RDPServerCertificateInfo(
            trusted: false,
            sha256: "aa:bb:cc",
            warnings: [RDPConnectionWarning(code: "unrecognized-certificate", message: "Self-signed")],
            host: "10.0.0.5"
        )
        let trusted = RDPServerCertificateInfo(trusted: true, sha256: "aa:bb:cc", warnings: [], host: "host.corp")

        // AVD pin match overrides system trust; mismatch rejects even when trusted.
        XCTAssertEqual(
            RDPBackend.evaluateCertificate(untrusted, expectedPinSHA256: "AA:BB:CC", allowSelfSigned: false, fallbackHost: "fallback"),
            .accept
        )
        guard case .pinMismatch = RDPBackend.evaluateCertificate(trusted, expectedPinSHA256: "11:22:33", allowSelfSigned: true, fallbackHost: "fallback") else {
            return XCTFail("expected pinMismatch")
        }

        // Unpinned connections enforce system trust unless user explicitly opted in.
        XCTAssertEqual(
            RDPBackend.evaluateCertificate(trusted, expectedPinSHA256: nil, allowSelfSigned: false, fallbackHost: "fallback"),
            .accept
        )
        guard case let .untrusted(host, reason) = RDPBackend.evaluateCertificate(untrusted, expectedPinSHA256: nil, allowSelfSigned: false, fallbackHost: "fallback") else {
            return XCTFail("expected untrusted")
        }
        XCTAssertEqual(host, "10.0.0.5")
        XCTAssertTrue(reason.contains("aa:bb:cc"), reason)

        XCTAssertEqual(
            RDPBackend.evaluateCertificate(untrusted, expectedPinSHA256: nil, allowSelfSigned: true, fallbackHost: "fallback"),
            .accept
        )
    }

    @MainActor
    func testRefusesUntrustedAVDGatewayBeforeBrokering() async {
        let backend = RDPBackend()
        XCTAssertFalse(backend.supportsDynamicDesktopResize)
        let endpoint = DeviceEndpoint(
            host: "pool.example",
            port: 3389,
            kind: .rdp,
            username: "user@corp.com",
            connectionFile: """
            full address:s:pool.example
            gatewaybrokeringtype:i:1
            gatewayhostname:s:evil.example
            """
        )
        await backend.connect(endpoint: endpoint, password: "secret")
        guard case .failed(let reason) = backend.state else {
            return XCTFail("expected .failed state, got \(backend.state)")
        }
        XCTAssertTrue(reason.contains("untrusted AVD gateway host"), reason)
    }

    func testToggleFlagsAndMacScancodesForWindows() {
        XCTAssertEqual(RDPBackend.toggleFlags(rawFlags: 0), [.numLock])
        XCTAssertEqual(
            RDPBackend.toggleFlags(rawFlags: UInt64(NSEvent.ModifierFlags.capsLock.rawValue)),
            [.numLock, .capsLock]
        )
        // Keypad Clear (0x47) must not toggle Windows Num Lock.
        XCTAssertNil(RDPMacKeyboardMapping.scancode(forKeyCode: 0x47))
        // F13 (kVK_F13 = 0x69) maps to Windows Set-1 0x64.
        XCTAssertEqual(RDPMacKeyboardMapping.scancode(forKeyCode: 0x69), RDPKeyboardScancode(code: 0x64))
    }

    func testRelativePointerFoldsDeltasAndClampsToFrame() {
        let mapper = RDPPointerMapper()
        XCTAssertTrue(mapper.relativePointer(dx: 10, dy: 5, buttons: []).isEmpty)

        mapper.setFrameSize(width: 100, height: 80)
        XCTAssertEqual(
            mapper.relativePointer(dx: 15, dy: 20, buttons: .left),
            [
                .pointerMove(x: 15, y: 20),
                .pointerButton(button: .left, isDown: true, x: 15, y: 20),
            ]
        )
        // Clamps to bottom-right edge and emits no duplicate button press.
        XCTAssertEqual(
            mapper.relativePointer(dx: 120, dy: 120, buttons: .left),
            [.pointerMove(x: 99, y: 79)]
        )
        // Clamps to top-left origin and releases left button.
        XCTAssertEqual(
            mapper.relativePointer(dx: -120, dy: -120, buttons: []),
            [
                .pointerMove(x: 0, y: 0),
                .pointerButton(button: .left, isDown: false, x: 0, y: 0),
            ]
        )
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

        // AVD gateway host allowlist.
        XCTAssertEqual(try EntraTokens.validatedGatewayHost("rdweb.wvd.microsoft.com"), "rdweb.wvd.microsoft.com")
        XCTAssertEqual(try EntraTokens.validatedGatewayHost("afdfp-rdgateway-r0.wvd.azure.us:443"), "afdfp-rdgateway-r0.wvd.azure.us")
        XCTAssertEqual(try EntraTokens.validatedGatewayHost("gw.wvd.azure.cn"), "gw.wvd.azure.cn")
        XCTAssertThrowsError(try EntraTokens.validatedGatewayHost("evil.example"))
        XCTAssertThrowsError(try EntraTokens.validatedGatewayHost("wvd.microsoft.com.evil.com"))
        XCTAssertThrowsError(try EntraTokens.validatedGatewayHost("evilwvd.microsoft.com"))
        XCTAssertThrowsError(try EntraTokens.validatedGatewayHost("https://rdweb.wvd.microsoft.com"))
        XCTAssertThrowsError(try EntraTokens.validatedGatewayHost("rdweb.wvd.microsoft.com/api"))

        // Client ID and scope allowlists + scoped cache key.
        XCTAssertEqual(
            try EntraTokens.validatedClientID("A85CF173-4192-42F8-81FA-777A763E6E2C"),
            "a85cf173-4192-42f8-81fa-777a763e6e2c"
        )
        XCTAssertThrowsError(try EntraTokens.validatedClientID("00000000-0000-0000-0000-000000000000"))

        XCTAssertEqual(
            try EntraTokens.validatedScope("https://www.wvd.microsoft.com/.default offline_access openid profile"),
            "https://www.wvd.microsoft.com/.default offline_access openid profile"
        )
        XCTAssertEqual(
            try EntraTokens.validatedScope("9cdead84-a844-4324-93f2-b2e6bb768d07/.default openid"),
            "9cdead84-a844-4324-93f2-b2e6bb768d07/.default openid"
        )
        XCTAssertThrowsError(try EntraTokens.validatedScope("https://graph.microsoft.com/.default offline_access"))
        XCTAssertThrowsError(try EntraTokens.validatedScope("https://evil.example/.default"))
        XCTAssertThrowsError(try EntraTokens.validatedScope("openid profile offline_access"))

        let keyA = EntraTokens.cacheKey(account: "u", authority: "a", clientID: "c1", scope: "s1")
        let keyB = EntraTokens.cacheKey(account: "u", authority: "a", clientID: "c2", scope: "s1")
        let keyC = EntraTokens.cacheKey(account: "u", authority: "a", clientID: "c1", scope: "s2")
        XCTAssertNotEqual(keyA, keyB)
        XCTAssertNotEqual(keyA, keyC)
    }

    @MainActor
    func testVideoRendererPassesUnpaddedFrameThroughZeroCopyAndUpdatesSize() throws {
        var srcBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            16,
            12,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &srcBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(srcBuffer)

        let renderer = RDPVideoRenderer()
        var reportedSizes: [CGSize] = []
        renderer.onVideoSizeChanged = { reportedSizes.append($0) }

        let snapshot = RDPGraphicsFrameSnapshot(
            frameID: 1,
            surfaceID: 1,
            codecID: 0,
            codecName: "avc444v2",
            pixelFormat: 0,
            destinationRect: RDPFrameRect(left: 0, top: 0, right: 16, bottom: 12),
            regionRects: [],
            encodedVideoData: Data()
        )
        renderer.present(RDPDecodedFramePresentation(frame: snapshot, imageBuffer: pb))

        XCTAssertEqual(reportedSizes, [CGSize(width: 16, height: 12)])
        let latest = try XCTUnwrap(renderer.latestFrame())
        XCTAssertTrue(latest === pb, "unpadded frames should be returned zero-copy without re-encoding")

        renderer.detach()
        XCTAssertNil(renderer.latestFrame())
    }

    @MainActor
    func testVideoRendererCropsPaddedNV12FrameLazilyForLatestFrame() throws {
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

        let renderer = RDPVideoRenderer()
        var reportedSizes: [CGSize] = []
        renderer.onVideoSizeChanged = { reportedSizes.append($0) }

        let snapshot = RDPGraphicsFrameSnapshot(
            frameID: 1,
            surfaceID: 1,
            codecID: 0,
            codecName: "avc420",
            pixelFormat: 0,
            destinationRect: RDPFrameRect(left: 0, top: 0, right: 10, bottom: 8),
            regionRects: [],
            encodedVideoData: Data()
        )
        renderer.present(RDPDecodedFramePresentation(frame: snapshot, imageBuffer: pb))

        XCTAssertEqual(reportedSizes, [CGSize(width: 10, height: 8)])
        let cropped = try XCTUnwrap(renderer.latestFrame())
        XCTAssertEqual(CVPixelBufferGetWidth(cropped), 10)
        XCTAssertEqual(CVPixelBufferGetHeight(cropped), 8)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(cropped))
        // Repeated reads on the same frame hit the cache.
        XCTAssertTrue(renderer.latestFrame() === cropped)

        CVPixelBufferLockBaseAddress(cropped, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(cropped, .readOnly) }
        let outBase = try XCTUnwrap(CVPixelBufferGetBaseAddress(cropped)).assumingMemoryBound(to: UInt8.self)
        let outStride = CVPixelBufferGetBytesPerRow(cropped)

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
