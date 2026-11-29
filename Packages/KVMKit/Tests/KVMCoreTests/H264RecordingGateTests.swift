// SPDX-License-Identifier: AGPL-3.0-or-later

import CoreMedia
import XCTest
@testable import KVMCore

final class H264RecordingGateTests: XCTestCase {
    private let sps: [UInt8] = [0x67, 1, 2]
    private let otherSPS: [UInt8] = [0x67, 9, 9]
    private let pps: [UInt8] = [0x68, 3]

    private func unit(_ nals: [UInt8]...) -> [UInt8] { nals.flatMap { [0, 0, 0, 1] + $0 } }
    private func idr(_ sps: [UInt8]) -> [UInt8] { unit(sps, pps, [0x65, 0xaa]) }
    private let delta: [UInt8] = [0, 0, 1, 0x41, 0xbb]
    private func at(_ ms: Int64) -> CMTime { CMTime(value: ms, timescale: 1000) }

    private func sample(_ output: H264RecordingGate.Output) -> H264RecordingGate.Sample? {
        switch output {
        case .drop: nil
        case let .startSegment(_, _, sample), let .sample(sample): sample
        }
    }

    func testDropsUntilAKeyframeThenTimesFromIt() {
        var gate = H264RecordingGate()
        XCTAssertEqual(gate.accept(delta, at: at(0)), .drop)
        XCTAssertEqual(gate.accept(unit(sps, pps), at: at(10)), .drop)  // parameter sets alone
        XCTAssertEqual(gate.accept(delta, at: at(20)), .drop)           // still no keyframe

        guard case let .startSegment(s, p, first) = gate.accept(unit([0x65, 0xaa]), at: at(100)) else {
            return XCTFail("a keyframe after parameter sets starts the file")
        }
        XCTAssertEqual(s, sps)
        XCTAssertEqual(p, pps)
        XCTAssertEqual(first, .init(avcc: [0, 0, 0, 2, 0x65, 0xaa], keyframe: true, time: .zero))

        let next = sample(gate.accept(delta, at: at(140)))
        XCTAssertEqual(next?.keyframe, false)
        XCTAssertEqual(next?.avcc, [0, 0, 0, 2, 0x41, 0xbb])
        XCTAssertEqual(next?.time, at(40))
    }

    func testTimesOnlyGrow() {
        var gate = H264RecordingGate()
        _ = gate.accept(idr(sps), at: at(100))
        let a = sample(gate.accept(delta, at: at(100)))!.time  // same tick as the keyframe
        let b = sample(gate.accept(delta, at: at(90)))!.time   // clock stepped back
        XCTAssertGreaterThan(a, .zero)
        XCTAssertGreaterThan(b, a)
    }

    func testNewParameterSetsStartANewSegmentAtTheNextKeyframe() {
        var gate = H264RecordingGate()
        _ = gate.accept(idr(sps), at: at(0))
        _ = gate.accept(delta, at: at(40))
        XCTAssertEqual(gate.accept(repeatingDelta(otherSPS), at: at(80)), .drop)
        XCTAssertTrue(gate.waitingForKeyframe)

        guard case let .startSegment(s, _, first) = gate.accept(idr(otherSPS), at: at(500)) else {
            return XCTFail("the keyframe with the new SPS opens a new file")
        }
        XCTAssertEqual(s, otherSPS)
        XCTAssertEqual(first.time, .zero)
        XCTAssertEqual(sample(gate.accept(delta, at: at(520)))?.time, at(20))
    }

    func testRepeatedIdenticalParameterSetsKeepTheSegment() {
        var gate = H264RecordingGate()
        _ = gate.accept(idr(sps), at: at(0))
        guard case let .sample(again) = gate.accept(idr(sps), at: at(1000)) else {
            return XCTFail("an IDR with the same SPS/PPS stays in the file")
        }
        XCTAssertTrue(again.keyframe)
        XCTAssertEqual(again.time, at(1000))
    }

    private func repeatingDelta(_ sps: [UInt8]) -> [UInt8] { unit(sps, pps, [0x41, 0xbb]) }
}
