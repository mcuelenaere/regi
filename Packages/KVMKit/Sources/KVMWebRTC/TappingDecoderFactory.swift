// SPDX-License-Identifier: AGPL-3.0-or-later

import KVMCore
import WebRTC

/// WebRTC's default decoders, with each H.264 decoder wrapped so the frame it
/// is handed (an Annex-B access unit) also goes to an `EncodedVideoTap`. The
/// ObjC SDK has no other place that sees received frames before decode.
final class TappingDecoderFactory: NSObject, RTCVideoDecoderFactory {
    private let inner = RTCDefaultVideoDecoderFactory()
    private let tap: EncodedVideoTap

    init(tap: EncodedVideoTap) {
        self.tap = tap
    }

    func createDecoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoDecoder)? {
        guard let decoder = inner.createDecoder(info) else { return nil }
        return info.name == kRTCVideoCodecH264Name ? TappingDecoder(decoder, tap: tap) : decoder
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] { inner.supportedCodecs() }
}

private final class TappingDecoder: NSObject, RTCVideoDecoder {
    private let inner: any RTCVideoDecoder
    private let tap: EncodedVideoTap

    /// libwebrtc's `WEBRTC_VIDEO_CODEC_OK_REQUEST_KEYFRAME`: the frame decoded
    /// fine, and the receiver should ask the sender for a keyframe (a PLI).
    private static let okRequestKeyframe = 4

    init(_ inner: any RTCVideoDecoder, tap: EncodedVideoTap) {
        self.inner = inner
        self.tap = tap
    }

    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) { inner.setCallback(callback) }
    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int { inner.startDecode(withNumberOfCores: numberOfCores) }
    func release() -> Int { inner.release() }
    func implementationName() -> String { inner.implementationName() }

    func decode(_ encodedImage: RTCEncodedImage, missingFrames: Bool,
                codecSpecificInfo info: (any RTCCodecSpecificInfo)?, renderTimeMs: Int64) -> Int {
        tap.deliver(encodedImage.buffer)
        let result = inner.decode(encodedImage, missingFrames: missingFrames,
                                  codecSpecificInfo: info, renderTimeMs: renderTimeMs)
        return result == 0 && tap.takeKeyframeRequest() ? Self.okRequestKeyframe : result
    }
}
