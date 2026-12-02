// SPDX-License-Identifier: AGPL-3.0-or-later

import XCTest
@testable import JetKVMKit

/// Round-trip and asymmetry tests for the WebRTC signaling envelope.
/// The defining peculiarity: the offer wraps `sd` in an object, but the
/// answer is a bare base64 string directly under `data`.
final class SignalingMessageTests: XCTestCase {
    private let decoder = JSONDecoder()
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        // Deterministic key order so we can compare to literal strings.
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    // MARK: - device-metadata

    func testDecodeDeviceMetadata() throws {
        let json = #"""
        {"type":"device-metadata","data":{"deviceVersion":"v0.4.7"}}
        """#.data(using: .utf8)!
        let msg = try decoder.decode(SignalingMessage.self, from: json)
        XCTAssertEqual(msg, .deviceMetadata(DeviceMetadata(deviceVersion: "v0.4.7")))
    }

    func testDecodeDeviceMetadataWithEmptyVersion() throws {
        // An empty deviceVersion indicates legacy firmware; we surface it
        // here so callers can decide to treat it as fatal (see plan).
        let json = #"""
        {"type":"device-metadata","data":{"deviceVersion":""}}
        """#.data(using: .utf8)!
        let msg = try decoder.decode(SignalingMessage.self, from: json)
        XCTAssertEqual(msg, .deviceMetadata(DeviceMetadata(deviceVersion: "")))
    }

    // MARK: - firmwareIsAtLeast

    func testFirmwareIsAtLeastEqualPasses() {
        let m = DeviceMetadata(deviceVersion: "0.5.9")
        XCTAssertTrue(m.firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastHigherPatchPasses() {
        let m = DeviceMetadata(deviceVersion: "0.5.10")
        XCTAssertTrue(m.firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastLowerPatchFails() {
        let m = DeviceMetadata(deviceVersion: "0.5.8")
        XCTAssertFalse(m.firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastHigherMinorPasses() {
        let m = DeviceMetadata(deviceVersion: "0.6.0")
        XCTAssertTrue(m.firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastHigherMajorPasses() {
        let m = DeviceMetadata(deviceVersion: "1.0.0")
        XCTAssertTrue(m.firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastStripsLeadingV() {
        let m = DeviceMetadata(deviceVersion: "v0.5.9")
        XCTAssertTrue(m.firmwareIsAtLeast("0.5.9"))
        XCTAssertTrue(m.firmwareIsAtLeast("v0.5.9"))
    }

    func testFirmwareIsAtLeastShortVersionPadsWithZeros() {
        // "0.5" treated as "0.5.0" → less than "0.5.9".
        XCTAssertFalse(DeviceMetadata(deviceVersion: "0.5").firmwareIsAtLeast("0.5.9"))
        // "0.5.9" trivially >= "0.5" (i.e. "0.5.0").
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.5.9").firmwareIsAtLeast("0.5"))
    }

    func testFirmwareIsAtLeastFailsClosedOnEmpty() {
        // Legacy firmware sends an empty deviceVersion; we already
        // treat that as a hard error elsewhere, but the gate must
        // stay off so it can't accidentally trip a feature path.
        XCTAssertFalse(DeviceMetadata(deviceVersion: "").firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastFailsClosedOnNonNumeric() {
        XCTAssertFalse(DeviceMetadata(deviceVersion: "garbage").firmwareIsAtLeast("0.5.9"))
        XCTAssertFalse(DeviceMetadata(deviceVersion: "0.5.x").firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastIgnoresDevChannelSuffix() {
        // The shape every dev-channel device reports: the Makefile's
        // VERSION_DEV is `<VERSION>-dev<UTC timestamp>`. Before the
        // suffix was stripped this failed to parse and silently put
        // dev firmware on the JSON-RPC wheel path.
        let m = DeviceMetadata(deviceVersion: "0.5.9-dev202609150904")
        XCTAssertTrue(m.firmwareIsAtLeast("0.5.9"))
        XCTAssertTrue(DeviceMetadata(deviceVersion: "v0.5.9-dev202609150904").firmwareIsAtLeast("0.5.9"))
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.5.9-dev").firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastComparesNumericCoreOfSuffixedVersions() {
        // A suffix must not promote a version that's genuinely older…
        XCTAssertFalse(DeviceMetadata(deviceVersion: "0.5.8-dev202609150904").firmwareIsAtLeast("0.5.9"))
        // …nor demote one that's newer.
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.6.0-dev202609150904").firmwareIsAtLeast("0.5.9"))
        XCTAssertTrue(DeviceMetadata(deviceVersion: "1.0.0-rc1").firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastPicksBinaryWheelPath() {
        // 0.5.11+ takes scroll over HID-RPC 0x04; older firmware over JSON-RPC.
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.5.11").firmwareIsAtLeast("0.5.11"))
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.5.11-dev202611191401").firmwareIsAtLeast("0.5.11"))
        XCTAssertFalse(DeviceMetadata(deviceVersion: "0.5.10").firmwareIsAtLeast("0.5.11"))
    }

    func testWheelPathFollowsSKU() {
        XCTAssertFalse(DeviceMetadata(deviceVersion: "0.5.20").wheelUsesHIDRPC(sku: "jetkvm-mini-ethernet"))
        XCTAssertFalse(DeviceMetadata(deviceVersion: "0.5.22").wheelUsesHIDRPC(sku: "jetkvm-mini-wifi"))
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.5.23-dev202612011351").wheelUsesHIDRPC(sku: "jetkvm-mini-ethernet"))
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.5.23").wheelUsesHIDRPC(sku: "jetkvm-mini-wifi"))
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.5.11").wheelUsesHIDRPC(sku: nil))
        XCTAssertFalse(DeviceMetadata(deviceVersion: "0.5.10").wheelUsesHIDRPC(sku: nil))
        XCTAssertFalse(DeviceMetadata(deviceVersion: "garbage").wheelUsesHIDRPC(sku: "jetkvm-mini-ethernet"))
    }

    func testFirmwareIsAtLeastIgnoresBuildMetadataSuffix() {
        XCTAssertTrue(DeviceMetadata(deviceVersion: "0.5.9+build7").firmwareIsAtLeast("0.5.9"))
        // `ota.go`'s compiled-in default when the Makefile didn't stamp
        // a version. Its numeric core is real and genuinely old, so it
        // must still fail the gate.
        XCTAssertFalse(DeviceMetadata(deviceVersion: "0.1.0+dev").firmwareIsAtLeast("0.5.9"))
    }

    func testFirmwareIsAtLeastStillFailsClosedOnSuffixOnlyVersion() {
        // Nothing numeric left after the cut — stay off.
        XCTAssertFalse(DeviceMetadata(deviceVersion: "-dev202609150904").firmwareIsAtLeast("0.5.9"))
        XCTAssertFalse(DeviceMetadata(deviceVersion: "v-dev").firmwareIsAtLeast("0.5.9"))
    }

    // MARK: - offer

    func testEncodeOfferWrapsSdpInSdField() throws {
        let msg = SignalingMessage.offer(sdpBase64: "BASE64SDP")
        let data = try encoder.encode(msg)
        let json = String(data: data, encoding: .utf8)
        XCTAssertEqual(json, #"{"data":{"sd":"BASE64SDP"},"type":"offer"}"#)
    }

    func testEncodeDecodeOfferRoundTrip() throws {
        let msg = SignalingMessage.offer(sdpBase64: "abcd1234==")
        let data = try encoder.encode(msg)
        let decoded = try decoder.decode(SignalingMessage.self, from: data)
        XCTAssertEqual(decoded, msg)
    }

    // MARK: - answer (asymmetric — bare string in `data`)

    func testDecodeAnswerExpectsBareStringInData() throws {
        let json = #"""
        {"type":"answer","data":"BASE64SDPANSWER"}
        """#.data(using: .utf8)!
        let msg = try decoder.decode(SignalingMessage.self, from: json)
        XCTAssertEqual(msg, .answer(sdpBase64: "BASE64SDPANSWER"))
    }

    func testEncodeAnswerProducesBareStringInData() throws {
        let msg = SignalingMessage.answer(sdpBase64: "ANS")
        let data = try encoder.encode(msg)
        let json = String(data: data, encoding: .utf8)
        XCTAssertEqual(json, #"{"data":"ANS","type":"answer"}"#)
    }

    func testDecodeAnswerWithSdWrapperFails() throws {
        // Make the asymmetry explicit: if the server ever changed to wrap
        // the answer like the offer, this would deserialize differently
        // and we'd want the test to break loudly.
        let json = #"""
        {"type":"answer","data":{"sd":"BASE64"}}
        """#.data(using: .utf8)!
        XCTAssertThrowsError(try decoder.decode(SignalingMessage.self, from: json))
    }

    // MARK: - new-ice-candidate

    func testDecodeIceCandidateAllFields() throws {
        let json = #"""
        {"type":"new-ice-candidate","data":{"candidate":"candidate:foo","sdpMid":"0","sdpMLineIndex":0,"usernameFragment":"abcd"}}
        """#.data(using: .utf8)!
        let msg = try decoder.decode(SignalingMessage.self, from: json)
        guard case .newIceCandidate(let c) = msg else {
            return XCTFail("expected newIceCandidate, got \(msg)")
        }
        XCTAssertEqual(c.candidate, "candidate:foo")
        XCTAssertEqual(c.sdpMid, "0")
        XCTAssertEqual(c.sdpMLineIndex, 0)
        XCTAssertEqual(c.usernameFragment, "abcd")
    }

    func testDecodeIceCandidateMinimal() throws {
        // pion serializes optional fields with omitempty; a minimal candidate
        // may carry only the candidate string.
        let json = #"""
        {"type":"new-ice-candidate","data":{"candidate":"end-of-candidates"}}
        """#.data(using: .utf8)!
        let msg = try decoder.decode(SignalingMessage.self, from: json)
        guard case .newIceCandidate(let c) = msg else {
            return XCTFail("expected newIceCandidate, got \(msg)")
        }
        XCTAssertEqual(c.candidate, "end-of-candidates")
        XCTAssertNil(c.sdpMid)
        XCTAssertNil(c.sdpMLineIndex)
    }

    // MARK: - unknown type

    func testDecodeUnknownTypeThrows() throws {
        let json = #"""
        {"type":"some-future-thing","data":{}}
        """#.data(using: .utf8)!
        XCTAssertThrowsError(try decoder.decode(SignalingMessage.self, from: json))
    }
}
