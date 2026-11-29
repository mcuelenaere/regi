// SPDX-License-Identifier: AGPL-3.0-or-later

import AVFoundation
import CoreMedia
import Foundation
import OSLog

private let log = Logger(subsystem: "app.regi.mac", category: "recording")

/// The compressed H.264 stream of a video pipeline, before decode: each
/// `deliver` is one access unit as an Annex-B byte stream, with the source's
/// own time for it when the pipeline has one. A renderer whose
/// pipeline has such a stream exposes one, so the App can record it to a
/// file without re-encoding.
///
/// The producer calls `deliver` on its decode thread; the consumer sets `sink`
/// from anywhere. Both sides go through the lock.
public final class EncodedVideoTap: @unchecked Sendable {
    private let lock = NSLock()
    private var _sink: Sink?
    private var _sawFrame = false
    private var _keyframeWanted = false

    public init() {}

    /// An access unit and its source time (nil: the source has none).
    public typealias Sink = @Sendable (_ accessUnit: [UInt8], _ time: CMTime?) -> Void

    /// Receives each access unit while set. Runs on the producer's thread.
    public var sink: Sink? {
        get { lock.withLock { _sink } }
        set { lock.withLock { _sink = newValue } }
    }

    /// Whether an access unit has come through, i.e. the stream is H.264
    /// right now (a VNC server can pick another encoding).
    public var sawFrame: Bool { lock.withLock { _sawFrame } }

    /// Producer side: hand over one access unit. `data` may point at memory
    /// the producer reuses, so it is copied, and only while a sink listens.
    /// `time` is the source's timestamp, e.g. RTP's 90 kHz clock; without
    /// one, the consumer uses arrival time.
    public func deliver(_ data: Data, time: CMTime? = nil) {
        let sink = lock.withLock { () -> Sink? in
            _sawFrame = true
            return _sink
        }
        sink?([UInt8](data), time)
    }

    /// Consumer side: ask the source for a keyframe, if it can send one.
    public func requestKeyframe() { lock.withLock { _keyframeWanted = true } }

    /// Producer side: true once per `requestKeyframe`.
    public func takeKeyframeRequest() -> Bool {
        lock.withLock {
            defer { _keyframeWanted = false }
            return _keyframeWanted
        }
    }
}

public enum H264 {
    /// Split an Annex-B byte stream into NAL units (start codes stripped).
    public static func nalUnits(in data: [UInt8]) -> [ArraySlice<UInt8>] {
        var units: [ArraySlice<UInt8>] = []
        let n = data.count
        func startCodeLength(at p: Int) -> Int? {
            if p + 4 <= n, data[p] == 0, data[p + 1] == 0, data[p + 2] == 0, data[p + 3] == 1 { return 4 }
            if p + 3 <= n, data[p] == 0, data[p + 1] == 0, data[p + 2] == 1 { return 3 }
            return nil
        }
        var p = 0
        var nalStart = -1
        while p < n {
            if let sc = startCodeLength(at: p) {
                if nalStart >= 0, p > nalStart { units.append(data[nalStart..<p]) }
                p += sc
                nalStart = p
            } else {
                p += 1
            }
        }
        if nalStart >= 0, nalStart < n { units.append(data[nalStart..<n]) }
        return units
    }

    /// NAL units in AVCC form: each with a 4-byte big-endian length.
    static func avcc(_ nals: [ArraySlice<UInt8>]) -> [UInt8] {
        var out: [UInt8] = []
        for nal in nals {
            withUnsafeBytes(of: UInt32(nal.count).bigEndian) { out.append(contentsOf: $0) }
            out.append(contentsOf: nal)
        }
        return out
    }
}

/// Decides what of an H.264 stream goes into a recording: nothing until a
/// keyframe that has its parameter sets, then every frame, timed from that
/// keyframe. New parameter sets (a resolution change) need a new file, so the
/// gate waits for the next keyframe and starts a new segment with it.
public struct H264RecordingGate {
    public enum Output: Equatable {
        /// Not recordable yet: no keyframe since the start or the last change.
        case drop
        /// Open a new file with these parameter sets; `sample` is its first frame.
        case startSegment(sps: [UInt8], pps: [UInt8], sample: Sample)
        case sample(Sample)
    }

    public struct Sample: Equatable {
        /// VCL NAL units in AVCC form.
        public var avcc: [UInt8]
        public var keyframe: Bool
        /// Presentation time from the start of its segment.
        public var time: CMTime
    }

    private var sps: [UInt8]?
    private var pps: [UInt8]?
    /// The parameter sets of the open segment, or nil while waiting for one.
    private var segmentParams: (sps: [UInt8], pps: [UInt8])?
    private var segmentStart = CMTime.zero
    private var lastTime = CMTime.invalid

    public init() {}

    /// Whether the gate is dropping frames until a keyframe.
    public var waitingForKeyframe: Bool { segmentParams == nil }

    /// Wait for the next keyframe, e.g. after a frame could not be written.
    public mutating func resync() { segmentParams = nil }

    /// `time` is when the access unit arrived, on any clock that only grows.
    public mutating func accept(_ accessUnit: [UInt8], at time: CMTime) -> Output {
        var vcl: [ArraySlice<UInt8>] = []
        var keyframe = false
        for nal in H264.nalUnits(in: accessUnit) {
            guard let header = nal.first else { continue }
            switch header & 0x1f {
            case 7: sps = Array(nal)
            case 8: pps = Array(nal)
            case 5: keyframe = true; vcl.append(nal)
            case 1: vcl.append(nal)
            default: break  // AUD, SEI, …: not needed in an MP4
            }
        }
        guard !vcl.isEmpty, let sps, let pps else { return .drop }

        if let open = segmentParams, open.sps != sps || open.pps != pps {
            segmentParams = nil  // resolution change: this file is done
        }
        if segmentParams == nil {
            guard keyframe else { return .drop }
            segmentParams = (sps, pps)
            segmentStart = time
            lastTime = .zero
            return .startSegment(sps: sps, pps: pps,
                                 sample: Sample(avcc: H264.avcc(vcl), keyframe: true, time: .zero))
        }
        // A file needs strictly increasing times; two units can arrive within
        // one clock tick, or carry the same source time.
        var pts = CMTimeSubtract(time, segmentStart)
        if CMTimeCompare(pts, lastTime) <= 0 {
            pts = CMTimeAdd(lastTime, CMTime(value: 1, timescale: H264FileRecorder.timescale))
        }
        lastTime = pts
        return .sample(Sample(avcc: H264.avcc(vcl), keyframe: keyframe, time: pts))
    }
}

/// Writes an `EncodedVideoTap`'s stream to MP4 files as it arrives, without
/// re-encoding. A resolution change closes the file and continues in a new
/// one ("name (2).mp4", …), since one MP4 track has one set of parameter sets.
public final class H264FileRecorder: @unchecked Sendable {
    /// The track's timescale: RTP's video clock, so source times keep their
    /// precision (AVAssetWriter's default, 600, rounds 60 fps frames together).
    static let timescale: CMTimeScale = 90_000
    private let tap: EncodedVideoTap
    private let directory: URL
    private let baseName: String
    /// Everything below runs on this queue.
    private let queue = DispatchQueue(label: "app.regi.mac.recording")
    private var gate = H264RecordingGate()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var files: [URL] = []
    private var lastKeyframeRequest = Date.distantPast
    private var stopped = false

    /// Called on the main actor with each file once it is complete.
    public var onFileFinished: (@MainActor @Sendable (URL) -> Void)?

    public init(tap: EncodedVideoTap, directory: URL, baseName: String) {
        self.tap = tap
        self.directory = directory
        self.baseName = baseName
    }

    public func start() {
        tap.requestKeyframe()
        lastKeyframeRequest = Date()
        let clock = CMClockGetHostTimeClock()
        tap.sink = { [weak self] unit, sourceTime in
            // ponytail: arrival time for sources without timestamps (VNC);
            // it carries the network's jitter into the file.
            let time = sourceTime ?? CMClockGetTime(clock)
            self?.queue.async { self?.receive(unit, at: time) }
        }
    }

    /// Stop listening and close the open file. Returns every file written.
    public func stop() async -> [URL] {
        tap.sink = nil
        return await withCheckedContinuation { continuation in
            queue.async {
                self.stopped = true
                self.finishSegment {
                    continuation.resume(returning: self.files)
                }
            }
        }
    }

    private func receive(_ unit: [UInt8], at time: CMTime) {
        guard !stopped else { return }
        switch gate.accept(unit, at: time) {
        case .drop:
            // The source sends keyframes rarely on a still screen; keep asking.
            if Date().timeIntervalSince(lastKeyframeRequest) > 1 {
                tap.requestKeyframe()
                lastKeyframeRequest = Date()
            }
        case let .startSegment(sps, pps, sample):
            finishSegment {}
            openSegment(sps: sps, pps: pps)
            append(sample)
        case let .sample(sample):
            append(sample)
        }
    }

    private func openSegment(sps: [UInt8], pps: [UInt8]) {
        var format: CMFormatDescription?
        let status = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p in
                let pointers = [s.baseAddress!, p.baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else {
            log.error("Recording: bad parameter sets (\(status))")
            gate.resync()
            return
        }
        let suffix = files.isEmpty ? "" : " (\(files.count + 1))"
        let url = directory.appendingPathComponent("\(baseName)\(suffix).mp4")
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = true
            input.mediaTimeScale = Self.timescale
            writer.add(input)
            guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer
            self.input = input
            files.append(url)
            log.info("Recording to \(url.lastPathComponent, privacy: .public)")
        } catch {
            log.error("Recording: cannot write \(url.path, privacy: .public): \(error, privacy: .public)")
            gate.resync()
        }
    }

    private func append(_ sample: H264RecordingGate.Sample) {
        guard let input, let format = input.sourceFormatHint else { return }
        // ponytail: a frame the writer can't take is dropped, and the rest of
        // its GOP with it (until the next keyframe); fine for a real-time input.
        guard input.isReadyForMoreMediaData, let buffer = Self.sampleBuffer(sample, format: format),
              input.append(buffer) else {
            log.notice("Recording: dropped a frame, waiting for a keyframe")
            gate.resync()
            return
        }
    }

    private func finishSegment(_ done: @escaping () -> Void) {
        guard let writer, let input else { return done() }
        self.writer = nil
        self.input = nil
        input.markAsFinished()
        let url = writer.outputURL
        writer.finishWriting { [onFileFinished] in
            if writer.status == .completed {
                if let onFileFinished { Task { @MainActor in onFileFinished(url) } }
            } else {
                log.error("Recording: finishing \(url.lastPathComponent, privacy: .public) failed: \(String(describing: writer.error), privacy: .public)")
            }
            done()
        }
    }

    private static func sampleBuffer(_ sample: H264RecordingGate.Sample, format: CMFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: sample.avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: sample.avcc.count, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
              let block,
              sample.avcc.withUnsafeBytes({ raw in
                  CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block,
                                                offsetIntoDestination: 0, dataLength: raw.count)
              }) == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: sample.time,
                                        decodeTimeStamp: .invalid)
        var size = sample.avcc.count
        var buffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer) == noErr,
              let buffer else { return nil }
        if !sample.keyframe,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return buffer
    }
}
