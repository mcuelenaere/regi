// SPDX-License-Identifier: AGPL-3.0-or-later

import AVFoundation
import AppKit
import KVMKit
import OSLog

private let log = Logger(subsystem: "app.regi.mac", category: "kvm-view")

/// `NSView` that hosts a backend-supplied `KVMVideoRenderer` (WebRTC or local)
/// and captures keyboard/mouse events for forwarding to the host.
///
/// The renderer's view does the heavy lifting (decode + rendering); we keep
/// first-responder + event handling on this host view so input lands in code
/// we control.
///
/// The view tracks the source video frame size via the renderer's
/// `onVideoSizeChanged` callback so it can compute the aspect-fit content rect
/// (the actual rendered video sub-rect within the view, accounting for
/// letterboxing / pillarboxing) and translate mouse coordinates accordingly.
/// Without this, the host cursor drifts out of sync with the user's cursor over
/// any black-bar regions.
final class KVMVideoView: NSView {
    /// The backend-supplied renderer whose view is embedded here. Owns the
    /// video pipeline (WebRTC or local); this view is just its host.
    private var renderer: (any KVMVideoRenderer)?
    private weak var session: Session?
    private var videoSize: CGSize = .zero
    /// Set by the SwiftUI representable when pointer-lock is engaged.
    /// When true, mouse events route through `Session.sendMouseRelative`
    /// (relative deltas, MouseReport opcode 0x06) instead of
    /// `sendPointerMotion` / `sendPointerButtonChange` (absolute,
    /// PointerReport opcode 0x03).
    var pointerLocked: Bool = false
    /// User opt-in for hiding the macOS cursor over the rendered
    /// video sub-rect. Off by default so the user can always see
    /// where they're clicking; on for users who'd rather rely on
    /// the host-rendered cursor alone (no double-cursor look).
    /// Driven by an @AppStorage toggle in KVMWindowView.
    var hideCursorOverVideo: Bool = false
    /// Remote pointer shape driven by backends whose video stream does not
    /// bake in the cursor (RDP). Nil for JetKVM/PiKVM/VNC.
    private var remoteCursor: RemoteCursor?
    private var cachedRemoteNSCursor: NSCursor?

    /// Trackpad-scroll accumulator. macOS trackpads fire at
    /// 60-120 Hz with sub-detent deltas; emitting one HID wheel
    /// report per NSEvent over-scrolls the host by an order of
    /// magnitude. We accumulate fractional deltas (scaled down)
    /// and drain integer detents at ~60 Hz via `wheelThrottler`.
    /// Real-wheel input bypasses this and goes through the
    /// existing `clampWheelDelta` path. See plan
    /// `ok-let-s-go-back-humble-mountain.md` for the tuning
    /// rationale.
    private var wheelAccumulator = WheelAccumulator(
        scale: KVMVideoView.wheelScale,
        capPerEmit: KVMVideoView.wheelEmitCap
    )
    private var wheelThrottler = InputThrottler(interval: KVMVideoView.wheelEmitInterval)

    /// Three tunable knobs for trackpad scroll. Pulled out as
    /// statics so they're easy to find and adjust after real-
    /// hardware testing.
    /// - `wheelScale`: raw delta units per emitted detent.
    ///   Calibrated for "slow 1s swipe ≈ 3 detents." Expect to
    ///   bisect in 20-50 range.
    /// - `wheelEmitCap`: max absolute detents per emit during
    ///   sustained input. Bounds the per-frame jump on the host;
    ///   residual drains in subsequent emit windows.
    /// - `wheelEmitInterval`: ~60 Hz emit rate. Matches typical
    ///   display refresh and the trackpad's own input rate, so
    ///   we don't queue up multiple events per window.
    private static let wheelScale: Double = 30
    private static let wheelEmitCap: Int8 = 10
    private static let wheelEmitInterval: Duration = .milliseconds(16)

    /// Cursor used inside `videoContentRect` while video is actually
    /// flowing — a 1×1 fully-transparent image. Avoids the
    /// double-cursor look (our local cursor + the host's cursor
    /// rendered into the video stream). Static so we build it once.
    private static let invisibleCursor: NSCursor = {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.lockFocus()
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: .zero)
    }()

    /// Files are being dragged over this view and the host can take them
    /// through OS Services: they are sent on release.
    fileprivate var fileDragAccepted = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        // Files dragged from Finder onto the video go to the host's
        // Downloads folder through OS Services.
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("KVMVideoView is created in code only")
    }

    /// Wire up the session this view forwards input to. Held weakly so
    /// the SwiftUI-owned `Session` lifetime drives release.
    func setSession(_ session: Session?) {
        self.session = session
        reportPreferredDesktopSize()
    }

    /// Update the remote cursor shape (RDP). Rebuilds the cached `NSCursor`
    /// only when the shape actually changes and updates immediately if the
    /// mouse is already inside the rendered video rect.
    func setRemoteCursor(_ cursor: RemoteCursor?) {
        guard cursor != remoteCursor else { return }
        remoteCursor = cursor
        cachedRemoteNSCursor = cursor.flatMap(Self.makeNSCursor(from:))
        refreshCursorRects()
        applyActiveVideoCursorIfHovered()
    }

    /// Embed a backend-supplied video renderer, replacing any previous one.
    /// The renderer owns the video pipeline (WebRTC or local); this view only
    /// hosts its `view` edge-to-edge and reacts to source-size changes for
    /// aspect-fit coordinate mapping.
    func attach(renderer: any KVMVideoRenderer) {
        if self.renderer === renderer { return }
        detach()
        self.renderer = renderer

        let rv = renderer.view
        rv.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rv)
        NSLayoutConstraint.activate([
            rv.topAnchor.constraint(equalTo: topAnchor),
            rv.bottomAnchor.constraint(equalTo: bottomAnchor),
            rv.leadingAnchor.constraint(equalTo: leadingAnchor),
            rv.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        renderer.onVideoSizeChanged = { [weak self] size in
            guard let self, size != self.videoSize else { return }
            self.updateVideoSize(size)
        }
    }

    /// Take the current renderer's view out of this one. The renderer stays
    /// hooked to its source: the backend owns it and detaches it on
    /// teardown. Detaching it here unhooked a WebRTC renderer from its track
    /// for good, so a view torn down and rebuilt around the same renderer
    /// (the no-signal card coming and going) never saw a frame again.
    func detach() {
        renderer?.onVideoSizeChanged = nil
        renderer?.view.removeFromSuperview()
        renderer = nil
    }

    /// The aspect-fit sub-rect of the rendered video within `bounds`.
    /// `RTCMTLNSVideoView` letterboxes/pillarboxes to preserve aspect, so
    /// the actual pixels of the host display occupy this sub-rect, not
    /// the whole view. We use this for mouse-coordinate translation.
    ///
    /// `regi-e2e` deliberately computes this a second time rather than
    /// reading it back, so a mistake here fails a test instead of hiding —
    /// see `VideoGeometry.contentRect`.
    private var videoContentRect: CGRect {
        // AVMakeRect degenerates (NaN / infinite) on a zero extent, so the
        // guard stays.
        guard videoSize.width > 0, videoSize.height > 0,
              bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        return AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
    }

    // MARK: - First responder + coordinate system

    override var acceptsFirstResponder: Bool { true }

    // MARK: - Accessibility
    //
    // Without this the view is invisible to the accessibility tree, so nothing
    // can ask where the video actually is on screen. `regi-e2e` needs exactly
    // that to convert a framebuffer pixel into a screen point, and it also
    // makes the video surface visible to real assistive technology.
    //
    // Set rather than overridden: `isAccessibilityElement` is a method on
    // NSView, not a property, so the property form does not override anything.
    private func configureAccessibility() {
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier(AXIdentifiers.sessionVideoView)
        setAccessibilityLabel(String(localized: "Host video"))
    }

    /// Use top-left origin so view-local coordinates match what the
    /// host expects (0..32767 normalized with 0,0 in the top-left).
    /// Without this, NSEvent.locationInWindow → view-local would have
    /// bottom-left origin and we'd have to flip Y manually.
    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureAccessibility()
        reportPreferredDesktopSize()
        // Drop any prior didBecomeKey observer (we may be moving from
        // one window to another, e.g. SwiftUI re-parenting on
        // representable updates).
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        guard let window else { return }
        window.makeFirstResponder(self)
        // Required for mouseMoved delivery. Without this NSWindow only
        // dispatches mouse-button events, not bare-cursor motion.
        window.acceptsMouseMovedEvents = true
        // viewDidMoveToWindow only fires once when we're added. Without
        // this observer, when a second KVM window opens and steals key
        // status, then the user clicks back to this one, NSWindow's
        // remembered first responder may have been lost and keystrokes
        // would have nowhere to go. Re-establishing on every become-key
        // is cheap insurance.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowBecameKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: window
        )
    }

    @objc private func windowBecameKey(_ notification: Notification) {
        guard let window else { return }
        if window.firstResponder !== self {
            log.debug("window became key — re-establishing first responder")
            window.makeFirstResponder(self)
        }
    }

    /// Make a click in a non-key window both activate the window and
    /// land in our event handlers. Without this, the first click on an
    /// unfocused window is silently consumed by activation, which feels
    /// broken with multiple KVM windows open.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Keyboard events

    override func keyDown(with event: NSEvent) {
        // NSEvent fires keyDown repeatedly on auto-repeat — we forward
        // each one. The host's HID stack handles repeat semantics.
        session?.sendKeypress(virtualKeyCode: event.keyCode, pressed: true, source: .appKit)
    }

    override func keyUp(with event: NSEvent) {
        session?.sendKeypress(virtualKeyCode: event.keyCode, pressed: false, source: .appKit)
    }

    override func flagsChanged(with event: NSEvent) {
        // Modifier press/release. We use event.keyCode (the specific
        // modifier key that toggled) rather than event.modifierFlags
        // (the combined union) so we can distinguish left vs right.
        session?.handleFlagsChanged(virtualKeyCode: event.keyCode,
                                    rawFlags: UInt64(event.modifierFlags.rawValue),
                                    source: .appKit)
    }

    // Suppress the system's "beep on unhandled keys" sound — we forward
    // every key, so to NSResponder there's no such thing as unhandled.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Only swallow when we have a session and the key has a
        // mapping; otherwise let it bubble (Cmd+Q etc. should still
        // close the app when input forwarding is off).
        guard session != nil else { return false }
        return false  // CGEventTap "Capture Keyboard" mode in M4 will
                      // be the path that swallows these.
    }

    // MARK: - Mouse events

    override func mouseMoved(with event: NSEvent) { sendPointer(event: event, motion: true) }
    override func mouseDragged(with event: NSEvent) { sendPointer(event: event, motion: true) }
    override func rightMouseDragged(with event: NSEvent) { sendPointer(event: event, motion: true) }
    override func otherMouseDragged(with event: NSEvent) { sendPointer(event: event, motion: true) }

    override func mouseDown(with event: NSEvent) { takeFocus(); sendPointer(event: event, motion: false) }
    override func mouseUp(with event: NSEvent) { sendPointer(event: event, motion: false) }
    override func rightMouseDown(with event: NSEvent) { takeFocus(); sendPointer(event: event, motion: false) }
    override func rightMouseUp(with event: NSEvent) { sendPointer(event: event, motion: false) }
    override func otherMouseDown(with event: NSEvent) { takeFocus(); sendPointer(event: event, motion: false) }
    override func otherMouseUp(with event: NSEvent) { sendPointer(event: event, motion: false) }

    /// A click on the host takes the keyboard back from whatever else in
    /// the window had it (a terminal of the panel under the video).
    private func takeFocus() {
        if let window, window.firstResponder !== self { window.makeFirstResponder(self) }
    }

    /// The window sends `mouseMoved` to its first responder only, not to
    /// the view under the pointer. While something else has focus (a
    /// terminal), this monitor hands moves over the video to us, so the
    /// host pointer still follows. With focus, the normal delivery does it.
    private var moveMonitor: Any?

    private func watchMovesWithoutFocus(in window: NSWindow?) {
        if let moveMonitor { NSEvent.removeMonitor(moveMonitor) }
        moveMonitor = nil
        guard let window else { return }
        moveMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self, weak window] event in
            guard let self, let window, event.window === window, window.firstResponder !== self,
                  bounds.contains(convert(event.locationInWindow, from: nil)) else { return event }
            sendPointer(event: event, motion: true)
            return event
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        watchMovesWithoutFocus(in: newWindow)
    }

    override func scrollWheel(with event: NSEvent) {
        // The backends take the physical wheel's motion in USB HID terms
        // (wheelY > 0 = rolled away from the user, wheelX > 0 = right),
        // exactly what a real mouse plugged into the target would send.
        // The target then applies its *own* natural-scrolling setting.
        //
        // NSEvent's deltas are not that. AppKit has already applied this
        // Mac's natural-scrolling setting to them (flagged by
        // isDirectionInvertedFromDevice), so undo it, or the target applies
        // it a second time. And with the flip undone, scrollingDeltaY matches
        // HID's sign but scrollingDeltaX runs opposite to HID's AC Pan
        // (positive = left), so X is negated as well.
        let device: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        let dy = device * event.scrollingDeltaY
        let dx = -device * event.scrollingDeltaX
        if event.hasPreciseScrollingDeltas {
            handleTrackpadScroll(event, dy: dy, dx: dx)
        } else {
            handleWheelScroll(dy: dy, dx: dx)
        }
    }

    /// Trackpad / Magic Mouse swipe path. Accumulates fractional
    /// `scrollingDelta` units and drains integer detents at the
    /// `wheelEmitInterval` cadence — see `WheelAccumulator` for the
    /// math. Flushes immediately at gesture end so the user's input
    /// isn't held back by the throttle on the final frame.
    private func handleTrackpadScroll(_ event: NSEvent, dy: CGFloat, dx: CGFloat) {
        let phase = event.phase
        let momentum = event.momentumPhase

        // .began: clear stale residual from any prior gesture. Same
        // for momentum's .began — a fresh momentum cycle is logically
        // a continuation, but resetting here is harmless because the
        // user's finger-down lifecycle already drained the gesture.
        if phase.contains(.began) {
            wheelAccumulator.reset()
            wheelThrottler.reset()
        }

        // .cancelled: user told the OS to discard the gesture. Drop
        // any accumulated detents on the floor; do not emit.
        if phase.contains(.cancelled) {
            wheelAccumulator.reset()
            wheelThrottler.reset()
            return
        }

        wheelAccumulator.add(deltaY: Double(dy), deltaX: Double(dx))

        // Flush at terminal events regardless of the throttle so the
        // last bit of accumulated motion lands on the host. Two
        // terminal events: (a) finger lift without momentum, (b)
        // momentum has finished decaying.
        let fingerEndedWithoutMomentum = phase.contains(.ended) && momentum.isEmpty
        let momentumEnded = momentum.contains(.ended)
        let shouldFlush = fingerEndedWithoutMomentum || momentumEnded || wheelThrottler.shouldEmit()
        guard shouldFlush else { return }

        let (y, x) = wheelAccumulator.flushInteger()
        if y != 0 || x != 0 {
            session?.sendWheelReport(wheelY: y, wheelX: x)
        }
    }

    /// Real-wheel path (USB mouse, scroll-wheel devices reporting
    /// `hasPreciseScrollingDeltas == false`). Events arrive at
    /// detent rate already, so we emit immediately per event using
    /// the same `clampWheelDelta` shape the web frontend uses.
    private func handleWheelScroll(dy: CGFloat, dx: CGFloat) {
        let yTick = Self.clampWheelDelta(dy)
        let xTick = Self.clampWheelDelta(dx)
        if yTick == 0 && xTick == 0 { return }
        session?.sendWheelReport(wheelY: yTick, wheelX: xTick)
    }

    /// Mirror of `useMouse.ts`'s `clampWheel`. Maps a non-precise
    /// (real-wheel) NSEvent delta to a small Int8 wheel tick: ±1
    /// for normal detents, `delta/100` for very fast (|delta| ≥ 100)
    /// wheel spins. Used only on the non-precise path; trackpad
    /// input uses `WheelAccumulator` instead.
    private static func clampWheelDelta(_ delta: CGFloat) -> Int8 {
        if delta == 0 { return 0 }
        let scaled: CGFloat
        if abs(delta) >= 100 {
            scaled = delta / 100
        } else {
            scaled = delta > 0 ? 1 : -1
        }
        return Int8(clamping: Int(scaled.rounded()))
    }

    /// Buttons currently held, tracked from the events themselves.
    ///
    /// This used to read `NSEvent.pressedMouseButtons`, which answers "what is
    /// down *right now*" rather than "what does this event say". Those differ
    /// whenever the handler runs slightly behind the input, and the press is
    /// then reported as no-buttons and lost.
    ///
    /// Measured end to end against a real host: with N ms between press and
    /// release, of 12 clicks the target received 0 at 0 ms, 7 at 4 ms, and all
    /// 12 at 10 ms. A partial failure at the margin is what a race looks like.
    private var heldButtons: MouseButtons = []

    /// `buttonNumber` is an index; `MouseButtons` is a bitmask over the same
    /// order (left, right, middle, back, forward), which is also the order
    /// `NSEvent.pressedMouseButtons` uses.
    private static func mask(for buttonNumber: Int) -> MouseButtons {
        guard (0...4).contains(buttonNumber) else { return [] }
        return MouseButtons(rawValue: 1 << UInt8(buttonNumber))
    }

    /// Last coordinates actually sent to the host.
    ///
    /// The anchor the suppression below measures against: it advances only
    /// when a report goes out, so a run of movements each too small to matter
    /// is compared against the last position the host was actually told about
    /// rather than against the previous event, and cannot drift.
    private var lastPointerCoords: (x: Int32, y: Int32)?

    /// Whether moving from `a` to `b` could actually shift the host's cursor.
    ///
    /// Compares the *magnitude* of the move against one source pixel rather
    /// than asking which pixel each position falls in. Bucketing by pixel
    /// looked equivalent and is not: it depends on a rounding convention we do
    /// not control, and the host does not use the same one. A six-unit tremor
    /// straddling a boundary — 16383 to 16389, which is 959.97 to 960.32 px —
    /// reads as a pixel change under `floor` while the host, rounding, sees no
    /// movement at all and draws a zero-delta drag. Measured on the rig: that
    /// exact report is the one that inflates the click count.
    private func movesHostCursor(from a: (x: Int32, y: Int32),
                                 to b: (x: Int32, y: Int32)) -> Bool {
        guard videoSize.width > 0, videoSize.height > 0 else { return a != b }
        let unitsPerPixelX = AbsolutePointer.unitsPerPixel(sourceExtent: videoSize.width)
        let unitsPerPixelY = AbsolutePointer.unitsPerPixel(sourceExtent: videoSize.height)
        return abs(CGFloat(b.x - a.x)) >= unitsPerPixelX
            || abs(CGFloat(b.y - a.y)) >= unitsPerPixelY    }

    private func sendPointer(event: NSEvent, motion: Bool) {
        guard let session else { return }

        // Update from the event before sending, so a press is reported as a
        // press no matter how quickly its release follows.
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            heldButtons.insert(Self.mask(for: event.buttonNumber))
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            heldButtons.remove(Self.mask(for: event.buttonNumber))
        default:
            break
        }
        let buttons = heldButtons

        if pointerLocked {
            // Pointer-lock engaged: send relative deltas via MouseReport
            // (opcode 0x06). Button events (motion=false) become
            // dx=dy=0 + new buttons bitmask so the host registers the
            // press/release at the cursor's pinned position. NSEvent
            // deltaX/Y are floating-point points; clamp to Int8 (-128..127)
            // — typical mouse motion is single digits.
            let dx = Int8(clamping: Int(event.deltaX.rounded()))
            let dy = Int8(clamping: Int(event.deltaY.rounded()))
            // Same rule as the absolute path below: a motion report that
            // cannot move the host cursor carries nothing and is not harmless.
            // Here it is simply a zero delta.
            if motion, dx == 0, dy == 0 { return }
            session.sendMouseRelative(dx: dx, dy: dy, buttons: buttons)
            return
        }

        // Absolute pointer mode (default).
        //
        // Motion events outside the video rect (letterbox bars,
        // toolbar, anywhere not over the actual host display) drop
        // — otherwise the host cursor walks toward the edge of its
        // screen tracking our cursor's clamped position. Button
        // events always send (clamped) so a drag that starts inside
        // and releases outside still produces a clean release on
        // the host.
        guard let coords = normalizedCoords(event: event, clampOutOfBounds: !motion) else { return }

        // Drop motion that cannot move the host cursor.
        //
        // The normalized space is 32767 units across whatever the source
        // actually is — roughly 17 units per pixel at 1920 wide — so a hand's
        // tremor easily changes the normalized value while still landing on
        // the same source pixel. Such a report carries no information, but it
        // is not harmless.
        //
        // Measured on a JetKVM rig and reproduced on PiKVM against a different
        // target, so it is not one device's firmware: of 11 clicks, exactly
        // one had a motion report sent between its press and its release, and
        // that was exactly the one the target reported with a click count of
        // 2. The other ten were clean. The target renders the report as a
        // zero-delta drag and bumps its click counter, so a single click
        // arrives as a double — which in Finder opens the item rather than
        // selecting it.
        //
        // This is specific to absolute pointing: a mouse plugged into the host
        // sends relative deltas and reports nothing when it has not moved,
        // which is the behaviour being restored here.
        if motion, let last = lastPointerCoords, !movesHostCursor(from: last, to: coords) { return }

        lastPointerCoords = (coords.x, coords.y)
        if motion {
            session.sendPointerMotion(normalizedX: coords.x, normalizedY: coords.y, buttons: buttons)
        } else {
            session.sendPointerButtonChange(normalizedX: coords.x, normalizedY: coords.y, buttons: buttons)
        }
    }

    /// Hide the cursor only while video is actively flowing — not
    /// while we're staring at the no-signal placeholder, where the
    /// user needs to read text and interact with the card. Also
    /// keeps the cursor visible while the connect-flow overlay
    /// (`ConnectionStatusView`) is up, which can sit over us during
    /// the gap between track attach and the first frame rendering;
    /// AppKit cursor rects are NSView-scoped and the SwiftUI
    /// overlay can't shadow them, so we have to check ourselves.
    ///
    /// Gated by the user opt-in (`hideCursorOverVideo`) — off by
    /// default. When pointer-lock is engaged, the cursor is hidden
    /// unconditionally via `NSCursor.hide()` in PointerLockManager
    /// regardless of this flag.
    override func layout() {
        super.layout()
        reportPreferredDesktopSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reportPreferredDesktopSize()
    }

    private func reportPreferredDesktopSize() {
        guard let session, session.supportsDynamicDesktopResize else { return }
        let w = Int(bounds.width.rounded())
        let h = Int(bounds.height.rounded())
        guard w >= 200, h >= 200 else { return }
        session.setPreferredDesktopSize(
            width: w,
            height: h,
            backingScaleFactor: window?.backingScaleFactor ?? 1
        )
    }

    /// Whether video is actively flowing and free of overlay/no-signal cards,
    /// so custom/hidden video cursors should apply over `videoContentRect`.
    private var isVideoActiveForCursor: Bool {
        guard renderer != nil else { return false }
        guard session?.hasReceivedFirstFrame == true else { return false }
        if let err = session?.videoState?.error, !err.isEmpty { return false }
        return true
    }

    /// Cursor to display over `videoContentRect`, or nil for the normal macOS cursor.
    /// Remote-cursor backends (RDP) always show the host's cursor shape because
    /// the video stream has no cursor baked in; other backends optionally hide
    /// the local cursor when `hideCursorOverVideo` is enabled.
    private var effectiveVideoCursor: NSCursor? {
        guard isVideoActiveForCursor else { return nil }
        if remoteCursor != nil {
            return cachedRemoteNSCursor ?? NSCursor.arrow
        }
        return hideCursorOverVideo ? Self.invisibleCursor : nil
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let cursor = effectiveVideoCursor else { return }
        // Limit the video cursor rect to the actual rendered video sub-rect.
        // Letterbox/pillarbox bands keep the normal cursor so the user can see
        // they're outside the stream.
        let rect = videoContentRect
        if rect.width > 0, rect.height > 0 {
            addCursorRect(rect, cursor: cursor)
        }
    }

    /// Immediately apply the new cursor when the mouse is already sitting inside
    /// `videoContentRect`, so border resize arrows appear without waiting for a
    /// cursor-rect boundary crossing.
    private func applyActiveVideoCursorIfHovered() {
        guard !pointerLocked, let window, window.isKeyWindow else { return }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard videoContentRect.contains(local) else { return }
        (effectiveVideoCursor ?? NSCursor.arrow).set()
    }

    private static func makeNSCursor(from cursor: RemoteCursor) -> NSCursor? {
        switch cursor {
        case .hidden:
            return Self.invisibleCursor
        case .systemDefault:
            return NSCursor.arrow
        case let .rgba(width, height, bytesPerRow, pixels, hotSpotX, hotSpotY):
            guard width > 0, height > 0,
                  let provider = CGDataProvider(data: pixels as CFData),
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let cgImage = CGImage(
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bitsPerPixel: 32,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                      provider: provider,
                      decode: nil,
                      shouldInterpolate: false,
                      intent: .defaultIntent
                  )
            else {
                return nil
            }
            let image = NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
            let clampedHotSpot = NSPoint(
                x: min(max(hotSpotX, 0), width - 1),
                y: min(max(hotSpotY, 0), height - 1)
            )
            return NSCursor(image: image, hotSpot: clampedHotSpot)
        }
    }

    /// Called from KVMVideoRepresentable.updateNSView when state that
    /// affects shouldHideCursorOverVideo may have changed (track
    /// attached/detached, video error appeared/cleared). AppKit will
    /// re-call resetCursorRects on the next opportunity.
    func refreshCursorRects() {
        window?.invalidateCursorRects(for: self)
    }

    /// View-local coordinates → 0..32767 normalized over the actual
    /// rendered video sub-rect.
    ///
    /// - `clampOutOfBounds: false` (motion events): returns nil when
    ///   the cursor is outside the video rect, so the caller can skip
    ///   sending a no-op pointer update.
    /// - `clampOutOfBounds: true` (button events): clamps to the
    ///   nearest edge of the video rect, so we can always emit
    ///   button up/down without leaving the host with a stuck button.
    private func normalizedCoords(event: NSEvent, clampOutOfBounds: Bool) -> (x: Int32, y: Int32)? {
        let videoRect = videoContentRect
        guard videoRect.width > 0, videoRect.height > 0 else { return nil }
        let local = convert(event.locationInWindow, from: nil)
        let videoX = local.x - videoRect.minX
        let videoY = local.y - videoRect.minY
        let inVideo = videoX >= 0 && videoX <= videoRect.width
                   && videoY >= 0 && videoY <= videoRect.height
        guard inVideo || clampOutOfBounds else { return nil }
        return (AbsolutePointer.normalize(videoX, extent: videoRect.width),
                AbsolutePointer.normalize(videoY, extent: videoRect.height))
    }
}

extension KVMVideoView {
    /// Common source-size handling for the active renderer: mark first frame,
    /// refresh cursor rects, and resize the window to the video aspect on a
    /// genuine aspect change.
    func updateVideoSize(_ size: CGSize) {
        // First non-zero size = first frame has actually rendered.
        // Tell Session so the connect-flow overlay can come down.
        if size.width > 0, size.height > 0 {
            session?.markFirstFrameReceived()
        }
        // The invisible-cursor rect is tied to videoContentRect,
        // which depends on videoSize — refresh when size changes.
        defer { window?.invalidateCursorRects(for: self) }
        let previousAspect: CGFloat = (videoSize.height > 0)
            ? videoSize.width / videoSize.height
            : 0
        videoSize = size
        guard size.width > 0, size.height > 0 else { return }
        let newAspect = size.width / size.height
        // Resize the window to match the video aspect on each genuine
        // aspect change — typically the first frame, or a host
        // resolution change mid-session. Skip for backends that dynamically
        // resize the remote desktop to fit our window (RDP Display Control),
        // so the window never snaps back against the user's drag.
        if session?.supportsDynamicDesktopResize != true, abs(newAspect - previousAspect) > 0.01 {
            DispatchQueue.main.async { [weak self] in
                self?.resizeWindowToVideoAspect(newAspect)
            }
        }
    }
}

extension KVMVideoView {
    /// Adjust the host NSWindow so that this view's bounds match
    /// `videoAspect`. We change the height (keeping width) anchored
    /// to the window's top-left, so the title-bar position is stable.
    /// No-op when fullscreen, miniaturized, or the bounds aspect
    /// already matches.
    fileprivate func resizeWindowToVideoAspect(_ videoAspect: CGFloat) {
        guard let window else { return }
        if window.styleMask.contains(.fullScreen) { return }
        if window.isMiniaturized { return }
        guard bounds.width > 0, bounds.height > 0 else { return }
        let currentAspect = bounds.width / bounds.height
        if abs(currentAspect - videoAspect) < 0.01 { return }

        // First attempt: keep video-area width, derive height from
        // the target aspect, fold the delta into the window. Window
        // chrome (title bar / toolbar / status strip) stays its own
        // height; we just grow/shrink the video area.
        let chromeWidth = max(window.frame.width - bounds.width, 0)
        let chromeHeight = max(window.frame.height - bounds.height, 0)
        var newBoundsHeight = bounds.width / videoAspect
        var newBoundsWidth = bounds.width
        var newFrame = window.frame
        newFrame.size.height = newBoundsHeight + chromeHeight
        newFrame.size.width = newBoundsWidth + chromeWidth
        // Anchor the top edge: y in macOS is bottom-up, so growing
        // height pushes the bottom-left up to keep the title bar at
        // the same screen y.
        newFrame.origin.y = window.frame.maxY - newFrame.size.height

        // If shrinking would violate the window's minSize, hold the
        // height at the floor and widen instead so the video aspect
        // still lands. Otherwise the floor would just leave us with
        // letterbox bars.
        let minHeight = window.minSize.height
        if minHeight > 0, newFrame.size.height < minHeight {
            newFrame.size.height = minHeight
            newFrame.origin.y = window.frame.maxY - minHeight
            newBoundsHeight = minHeight - chromeHeight
            newBoundsWidth = newBoundsHeight * videoAspect
            newFrame.size.width = max(newBoundsWidth + chromeWidth, window.minSize.width)
        }

        // Clamp to the active screen so we don't end up off-edge or
        // taller/wider than the visible area.
        if let visible = window.screen?.visibleFrame {
            if newFrame.height > visible.height {
                let scale = visible.height / newFrame.height
                newFrame.size.height = visible.height
                newFrame.size.width = newFrame.size.width * scale
            }
            if newFrame.width > visible.width {
                let scale = visible.width / newFrame.width
                newFrame.size.width = visible.width
                newFrame.size.height = newFrame.size.height * scale
            }
            if newFrame.maxY > visible.maxY {
                newFrame.origin.y = visible.maxY - newFrame.height
            }
            if newFrame.minY < visible.minY {
                newFrame.origin.y = visible.minY
            }
            if newFrame.maxX > visible.maxX {
                newFrame.origin.x = visible.maxX - newFrame.width
            }
            if newFrame.minX < visible.minX {
                newFrame.origin.x = visible.minX
            }
        }
        window.setFrame(newFrame, display: true, animate: true)
    }
}

// MARK: - Drag destination
//
// A host with OS Services takes files dropped on the video into its
// Downloads folder; they are sent on release, with no drag on the host.
extension KVMVideoView {
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileDragAccepted = !Self.fileURLs(from: sender).isEmpty && session?.canDropFiles == true
        return fileDragAccepted ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileDragAccepted ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        fileDragAccepted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard fileDragAccepted else { return false }
        fileDragAccepted = false
        session?.dropFiles(Self.fileURLs(from: sender))
        return true
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        fileDragAccepted = false
    }

    private static func fileURLs(from sender: NSDraggingInfo) -> [URL] {
        let objects = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        return objects ?? []
    }
}
