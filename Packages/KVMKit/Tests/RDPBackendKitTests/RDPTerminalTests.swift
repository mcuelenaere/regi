// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import KVMCore
import XCTest
@testable import RDPBackendKit

final class RDPTerminalProtocolTests: XCTestCase {
    func testRoundTripAllMultiplexedFramesByteByByte() throws {
        let frames: [RDPTerminalFrame] = [
            .start(sessionID: 1, cols: 120, rows: 30, command: "pwsh.exe"),
            .start(sessionID: 2, cols: 80, rows: 24, command: ""),
            .data(sessionID: 1, data: Data("echo hello\r\n".utf8)),
            .resize(sessionID: 2, cols: 132, rows: 43),
            .close(sessionID: 2),
            .exit(sessionID: 1, exitCode: 0),
            .exit(sessionID: 2, exitCode: 42),
            .error(sessionID: 3, message: "spawn failed"),
            .error(sessionID: 0, message: "channel error"),
            .ping(Data([1, 2, 3, 4])),
            .pong(Data([1, 2, 3, 4])),
        ]

        var wire = Data()
        for frame in frames {
            frame.encode(into: &wire)
        }

        // Feed byte-by-byte to exercise partial 9-byte headers and payloads.
        var decoder = RDPTerminalFrameDecoder()
        var decoded: [RDPTerminalFrame] = []
        for byte in wire {
            decoder.push(Data([byte]))
            while let frame = try decoder.nextFrame() {
                decoded.append(frame)
            }
        }
        XCTAssertEqual(decoded, frames)
        XCTAssertEqual(frames[0].sessionID, 1)
        XCTAssertEqual(frames[1].sessionID, 2)
        XCTAssertEqual(frames[9].sessionID, RDPTerminalProtocol.controlSessionID)
    }

    func testExactWireEncodingMatchesRdptyMultiplexedSpec() {
        // Data(session=1, "hi") -> [0x01, 1,0,0,0, 2,0,0,0, 'h', 'i']
        XCTAssertEqual(
            RDPTerminalFrame.data(sessionID: 1, data: Data("hi".utf8)).encode(),
            Data([0x01, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x68, 0x69])
        )
        // Resize(session=2, 120, 30)
        XCTAssertEqual(
            RDPTerminalFrame.resize(sessionID: 2, cols: 120, rows: 30).encode(),
            Data([0x02, 0x02, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x78, 0x00, 0x1E, 0x00])
        )
        // Start(session=3, 100, 25, "cmd.exe")
        XCTAssertEqual(
            RDPTerminalFrame.start(sessionID: 3, cols: 100, rows: 25, command: "cmd.exe").encode(),
            Data([0x05, 0x03, 0x00, 0x00, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x64, 0x00, 0x19, 0x00]) + Data("cmd.exe".utf8)
        )
        // Exit(session=1, code=1)
        XCTAssertEqual(
            RDPTerminalFrame.exit(sessionID: 1, exitCode: 1).encode(),
            Data([0x03, 0x01, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00])
        )
        // Close(session=4) -> empty payload
        XCTAssertEqual(
            RDPTerminalFrame.close(sessionID: 4).encode(),
            Data([0x08, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        )
        // Ping([0xAA]) -> session_id = 0
        XCTAssertEqual(
            RDPTerminalFrame.ping(Data([0xAA])).encode(),
            Data([0x06, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0xAA])
        )
    }

    func testRejectsMalformedAndOversizedFrames() {
        var decoder = RDPTerminalFrameDecoder()

        // Invalid Resize payload (2 bytes instead of 4)
        decoder.push(Data([0x02, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x50, 0x00]))
        XCTAssertThrowsError(try decoder.nextFrame()) { error in
            XCTAssertEqual(
                error as? RDPTerminalProtocolError,
                .invalidPayload(kind: "Resize", expected: "4 bytes", got: 2)
            )
        }

        // Invalid Exit payload (1 byte instead of 4)
        decoder.push(Data([0x03, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]))
        XCTAssertThrowsError(try decoder.nextFrame()) { error in
            XCTAssertEqual(
                error as? RDPTerminalProtocolError,
                .invalidPayload(kind: "Exit", expected: "4 bytes", got: 1)
            )
        }

        // Invalid Close payload (1 byte instead of 0)
        decoder.push(Data([0x08, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0xFF]))
        XCTAssertThrowsError(try decoder.nextFrame()) { error in
            XCTAssertEqual(
                error as? RDPTerminalProtocolError,
                .invalidPayload(kind: "Close", expected: "0 bytes", got: 1)
            )
        }

        // Unknown tag
        decoder.push(Data([0xFF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
        XCTAssertThrowsError(try decoder.nextFrame()) { error in
            XCTAssertEqual(error as? RDPTerminalProtocolError, .unknownFrameType(0xFF))
        }

        // Invalid UTF-8 in Error frame
        decoder.push(Data([0x04, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0xFF, 0xFE]))
        XCTAssertThrowsError(try decoder.nextFrame()) { error in
            XCTAssertEqual(error as? RDPTerminalProtocolError, .invalidUTF8)
        }

        // Oversized payload (> 1 MiB)
        let huge = UInt32(RDPTerminalProtocol.maxPayloadLength + 1)
        var bad = Data([0x01, 0x00, 0x00, 0x00, 0x00])
        var le = huge.littleEndian
        withUnsafeBytes(of: &le) { bad.append(contentsOf: $0) }
        decoder.push(bad)
        XCTAssertThrowsError(try decoder.nextFrame()) { error in
            XCTAssertEqual(
                error as? RDPTerminalProtocolError,
                .payloadTooLarge(RDPTerminalProtocol.maxPayloadLength + 1)
            )
        }
    }
}

final class RDPTerminalControllerTests: XCTestCase {
    private final class MockTransport: RDPTerminalTransport, @unchecked Sendable {
        let channelID: UInt32
        private let lock = NSLock()
        private var ended = false
        private var sentPayloads: [Data] = []
        private var closeCount = 0

        init(channelID: UInt32) {
            self.channelID = channelID
        }

        var isEnded: Bool {
            lock.withLock { ended }
        }

        var sentFrames: [RDPTerminalFrame] {
            let raw = lock.withLock { sentPayloads }
            var decoder = RDPTerminalFrameDecoder()
            var frames: [RDPTerminalFrame] = []
            for chunk in raw {
                decoder.push(chunk)
                while let f = try? decoder.nextFrame() {
                    frames.append(f)
                }
            }
            return frames
        }

        var closedCount: Int {
            lock.withLock { closeCount }
        }

        @discardableResult
        func send(_ payload: Data) -> Bool {
            lock.withLock {
                guard !ended else { return false }
                sentPayloads.append(payload)
                return true
            }
        }

        @discardableResult
        func close() -> Bool {
            lock.withLock {
                guard !ended else { return false }
                ended = true
                closeCount += 1
                return true
            }
        }
    }

    @MainActor
    func testMultiplexedParallelShellsIndependentLifecycleAndDVCStaysOpen() async throws {
        let controller = RDPTerminalController()
        XCTAssertFalse(controller.canOpenTerminal)

        let transport = MockTransport(channelID: 10)
        controller.channelOpened(transport)
        XCTAssertTrue(controller.canOpenTerminal)

        // Open two parallel shells over the same single DVC.
        let g1 = try controller.openTerminal()
        XCTAssertTrue(controller.canOpenTerminal)
        let g2 = try controller.openTerminal()
        XCTAssertTrue(controller.canOpenTerminal)

        g1.resize(rows: 24, cols: 100)
        g2.resize(rows: 30, cols: 120)
        g1.resize(rows: 26, cols: 110)
        g1.send(Data("echo one\r".utf8))
        g2.send(Data("echo two\r".utf8))

        XCTAssertEqual(
            transport.sentFrames,
            [
                .start(sessionID: 1, cols: 100, rows: 24, command: ""),
                .start(sessionID: 2, cols: 120, rows: 30, command: ""),
                .resize(sessionID: 1, cols: 110, rows: 26),
                .data(sessionID: 1, data: Data("echo one\r".utf8)),
                .data(sessionID: 2, data: Data("echo two\r".utf8)),
            ]
        )

        // Interleaved output + Ping + Exit for session 1; session 2 stays alive!
        var combined = Data()
        combined.append(RDPTerminalFrame.ping(Data([0xDE, 0xAD])).encode())
        combined.append(RDPTerminalFrame.data(sessionID: 1, data: Data("one\r\n".utf8)).encode())
        combined.append(RDPTerminalFrame.data(sessionID: 2, data: Data("two\r\n".utf8)).encode())
        combined.append(RDPTerminalFrame.exit(sessionID: 1, exitCode: 0).encode())

        // Split arbitrarily to verify stream reassembly across chunks.
        let split = combined.count / 2
        controller.channelReceivedData(channelID: 10, data: Data(combined.prefix(split)))
        controller.channelReceivedData(channelID: 10, data: Data(combined.dropFirst(split)))

        var out1 = Data()
        for await chunk in g1.output {
            out1.append(chunk)
        }
        XCTAssertEqual(out1, Data("one\r\n".utf8))
        let reason1 = await g1.endReason()
        XCTAssertEqual(reason1, "The shell exited")

        // DVC must NOT have been closed when session 1 exited; Ping must have been answered.
        XCTAssertEqual(transport.closedCount, 0)
        XCTAssertEqual(transport.sentFrames.last, .pong(Data([0xDE, 0xAD])))

        // Closing session 2 from the client sends Frame::Close(2) without closing the DVC.
        g2.close()
        XCTAssertEqual(transport.closedCount, 0)
        XCTAssertEqual(transport.sentFrames.last, .close(sessionID: 2))

        var out2 = Data()
        for await chunk in g2.output {
            out2.append(chunk)
        }
        XCTAssertEqual(out2, Data("two\r\n".utf8))

        // Opening a third shell immediately works on the still-open DVC with sessionID 3.
        let g3 = try controller.openTerminal()
        g3.resize(rows: 20, cols: 80)
        XCTAssertEqual(transport.sentFrames.last, .start(sessionID: 3, cols: 80, rows: 20, command: ""))
        g3.close()
    }

    @MainActor
    func testNonZeroExitPerSessionErrorAndChannelError() async throws {
        let controller = RDPTerminalController()
        let transport = MockTransport(channelID: 1)
        controller.channelOpened(transport)

        let g1 = try controller.openTerminal()
        let g2 = try controller.openTerminal()
        let g3 = try controller.openTerminal()

        controller.channelReceivedData(channelID: 1, data: RDPTerminalFrame.exit(sessionID: 1, exitCode: 42).encode())
        for await _ in g1.output {}
        let r1 = await g1.endReason()
        XCTAssertEqual(r1, "The shell exited with code 42")

        // Per-session error only ends session 2; session 3 remains open.
        controller.channelReceivedData(
            channelID: 1,
            data: RDPTerminalFrame.error(sessionID: 2, message: "CreateProcessW failed").encode()
        )
        for await _ in g2.output {}
        let r2 = await g2.endReason()
        XCTAssertEqual(r2, "Terminal error: CreateProcessW failed")
        XCTAssertEqual(transport.closedCount, 0)
        XCTAssertTrue(controller.canOpenTerminal)

        // Channel-wide error (sessionID = 0) ends remaining shells and closes the DVC.
        controller.channelReceivedData(
            channelID: 1,
            data: RDPTerminalFrame.error(sessionID: 0, message: "protocol violation").encode()
        )
        for await _ in g3.output {}
        let r3 = await g3.endReason()
        XCTAssertEqual(r3, "Terminal error: protocol violation")
        XCTAssertEqual(transport.closedCount, 1)
        XCTAssertFalse(controller.canOpenTerminal)
    }

    @MainActor
    func testImmediateModeAdoptsSession1WithoutDuplicateStartAndAllowsParallelShells() async throws {
        let controller = RDPTerminalController()
        let transport = MockTransport(channelID: 5)
        controller.channelOpened(transport)

        // Simulate `--immediate` mode: data for session_id = 1 arrives before any tab opens.
        controller.channelReceivedData(
            channelID: 5,
            data: RDPTerminalFrame.data(sessionID: 1, data: Data("PS C:\\> ".utf8)).encode()
        )
        XCTAssertTrue(controller.canOpenTerminal)

        // First tab adopts session 1 and sends Resize (not Start, which would collide with running session 1).
        let g1 = try controller.openTerminal()
        g1.resize(rows: 25, cols: 90)
        XCTAssertEqual(transport.sentFrames, [.resize(sessionID: 1, cols: 90, rows: 25)])

        // Second tab starts a fresh parallel shell under session 2.
        let g2 = try controller.openTerminal()
        g2.resize(rows: 25, cols: 90)
        XCTAssertEqual(
            transport.sentFrames,
            [
                .resize(sessionID: 1, cols: 90, rows: 25),
                .start(sessionID: 2, cols: 90, rows: 25, command: ""),
            ]
        )

        g1.close()
        g2.close()
        var received1 = Data()
        for await chunk in g1.output {
            received1.append(chunk)
        }
        XCTAssertEqual(received1, Data("PS C:\\> ".utf8))
        XCTAssertEqual(transport.closedCount, 0)
    }

    @MainActor
    func testResetEndsAllActiveShellsWithDisconnectedReason() async throws {
        let controller = RDPTerminalController()
        let transport = MockTransport(channelID: 9)
        controller.channelOpened(transport)
        let g1 = try controller.openTerminal()
        let g2 = try controller.openTerminal()

        controller.reset(reason: "Disconnected")
        XCTAssertFalse(controller.canOpenTerminal)

        for await _ in g1.output {}
        for await _ in g2.output {}
        let r1 = await g1.endReason()
        let r2 = await g2.endReason()
        XCTAssertEqual(r1, "Disconnected")
        XCTAssertEqual(r2, "Disconnected")
    }
}
