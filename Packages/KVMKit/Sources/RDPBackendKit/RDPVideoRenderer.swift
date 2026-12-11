// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import CoreGraphics
import CoreImage
import CoreVideo
import KVMCore
import RDPKit
import RDPKitAppKit

/// Renders decoded RDP frames zero-copy through `RDPKitAppKit`'s
/// `RDPRemoteDesktopVideoView` (`AVSampleBufferDisplayLayer`) and
/// `RDPFramePresenter` (`CADisplayLink` pacing).
///
/// `RDPFrameSampleBufferFactory` wraps each `CVImageBuffer` (VideoToolbox NV12
/// or Metal/compositor 32BGRA) directly into a `CMSampleBuffer` and attaches
/// `kCVImageBufferCleanApertureKey` for coded padding, so the live video path
/// performs no pixel copies or color-space conversions.
@MainActor
public final class RDPVideoRenderer: KVMVideoRenderer {
    public var view: NSView { hostView }
    public var onVideoSizeChanged: ((CGSize) -> Void)?

    private let hostView = HostView()
    private let videoView = RDPRemoteDesktopVideoView()
    private let framePresenter: RDPFramePresenter
    private var lastPresentation: RDPDecodedFramePresentation?
    private var cachedCroppedFrame: (source: ObjectIdentifier, width: Int, height: Int, buffer: CVPixelBuffer)?
    private var videoSize: CGSize = .zero
    private lazy var ciContext = CIContext()
    private let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public init() {
        framePresenter = RDPFramePresenter(videoView: videoView)

        hostView.wantsLayer = true
        hostView.layer?.backgroundColor = NSColor.black.cgColor

        videoView.translatesAutoresizingMaskIntoConstraints = false
        hostView.addSubview(videoView)
        NSLayoutConstraint.activate([
            videoView.topAnchor.constraint(equalTo: hostView.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: hostView.bottomAnchor),
            videoView.leadingAnchor.constraint(equalTo: hostView.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: hostView.trailingAnchor),
        ])

        let clockView = framePresenter.clockView
        clockView.translatesAutoresizingMaskIntoConstraints = false
        hostView.addSubview(clockView)

        framePresenter.onShow = { [weak self] presentation in
            self?.noteShownFrame(presentation)
        }
        hostView.onMovedToWindow = { [weak self] in
            self?.reapplyLastPresentationIfNeeded()
        }
    }

    /// Hand one decoded RDP frame to the display-link-paced sample buffer layer.
    func present(_ presentation: RDPDecodedFramePresentation) {
        let imageBuffer = presentation.imageBuffer
        if cachedCroppedFrame?.source != ObjectIdentifier(imageBuffer) {
            cachedCroppedFrame = nil
        }
        lastPresentation = presentation
        framePresenter.present(presentation)
    }

    /// Pace frames to the display refresh while connected; turning pacing off
    /// flushes any waiting frame immediately (matching RDPeek).
    func setPacing(_ enabled: Bool) {
        framePresenter.isPacing = enabled
    }

    /// Flush the display layer and drop the retained frame (on disconnect / new session).
    func clear() {
        framePresenter.clear()
        lastPresentation = nil
        cachedCroppedFrame = nil
        videoSize = .zero
    }

    public func latestFrame() -> CVPixelBuffer? {
        guard let presentation = lastPresentation else { return nil }
        let imageBuffer = presentation.imageBuffer
        let bufferWidth = CVPixelBufferGetWidth(imageBuffer)
        let bufferHeight = CVPixelBufferGetHeight(imageBuffer)
        let width = min(Int(presentation.frame.width), bufferWidth)
        let height = min(Int(presentation.frame.height), bufferHeight)
        guard width > 0, height > 0 else { return nil }

        // Fast path: no macroblock padding, hand the decoded CVPixelBuffer straight out.
        if width == bufferWidth && height == bufferHeight {
            return imageBuffer
        }

        // Core Image (used by MCP ScreenReader) ignores kCVImageBufferCleanApertureKey,
        // so crop macroblock-padded frames lazily only when a reader asks for pixels.
        let sourceID = ObjectIdentifier(imageBuffer)
        if let cached = cachedCroppedFrame,
           cached.source == sourceID,
           cached.width == width,
           cached.height == height
        {
            return cached.buffer
        }
        guard let cropped = cropTopLeft(
            imageBuffer,
            bufferHeight: bufferHeight,
            width: width,
            height: height
        ) else {
            return imageBuffer
        }
        cachedCroppedFrame = (sourceID, width, height, cropped)
        return cropped
    }

    public func detach() {
        clear()
        onVideoSizeChanged = nil
    }

    private func noteShownFrame(_ presentation: RDPDecodedFramePresentation) {
        let bufferWidth = CVPixelBufferGetWidth(presentation.imageBuffer)
        let bufferHeight = CVPixelBufferGetHeight(presentation.imageBuffer)
        let width = min(Int(presentation.frame.width), bufferWidth)
        let height = min(Int(presentation.frame.height), bufferHeight)
        guard width > 0, height > 0 else { return }

        let size = CGSize(width: width, height: height)
        if size != videoSize {
            videoSize = size
            onVideoSizeChanged?(size)
        }
    }

    /// `RDPRemoteDesktopVideoView.viewWillMove(toWindow: nil)` clears its
    /// display layer when removed from a window. If `KVMVideoView` re-parents
    /// this renderer back into a window while the desktop is idle, show the
    /// last frame again immediately so the canvas never stays blank.
    private func reapplyLastPresentationIfNeeded() {
        guard hostView.window != nil, let lastPresentation else { return }
        framePresenter.clear()
        framePresenter.present(lastPresentation)
    }

    private func cropTopLeft(
        _ source: CVPixelBuffer,
        bufferHeight: Int,
        width: Int,
        height: Int
    ) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var dst: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &dst
        ) == kCVReturnSuccess,
            let dst
        else { return nil }

        // Core Image origin is bottom-left; top-left crop sits at y = bufferHeight - height.
        let cropY = CGFloat(bufferHeight - height)
        let ciImage = CIImage(cvImageBuffer: source)
            .cropped(to: CGRect(x: 0, y: cropY, width: CGFloat(width), height: CGFloat(height)))
            .transformed(by: CGAffineTransform(translationX: 0, y: -cropY))
        ciContext.render(
            ciImage,
            to: dst,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: sRGBColorSpace
        )
        return dst
    }
}

private final class HostView: NSView {
    var onMovedToWindow: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onMovedToWindow?()
        }
    }
}
