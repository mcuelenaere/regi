// SPDX-License-Identifier: AGPL-3.0-or-later

import SwiftUI
import KVMKit

struct KVMWindowView: View {
    /// The session window is full screen: the toolbar is hidden, so its
    /// controls move to `fullscreenControls`.
    let isFullscreen: Bool
    /// For the names of screenshots and recordings.
    let hostName: String
    @Environment(Session.self) private var session
    @State private var capture = SessionCapture()
    @State private var capturer = KeyboardCapturer()
    @State private var pointerLock = PointerLockManager()
    @State private var hostKey = HostKeyDetector()
    @State private var keyboardMonitor: Any?
    @State private var resignObserver: NSObjectProtocol?
    @State private var showControls = false
    @State private var showStats = false
    @State private var fullscreenBarOpen = false
    /// Full screen only: the pointer is within `handleRevealZone` of the top
    /// edge, which is when the handle for the session controls shows.
    @State private var pointerNearTop = false
    @State private var pointerMonitor: Any?
    private static let handleRevealZone: CGFloat = 40

    /// UserDefaults key for the "Don't show this again" preference on
    /// the pointer-lock confirmation dialog.
    private static let skipPointerLockConfirmKey = "RegiSkipPointerLockConfirmation"

    /// User opt-in for hiding the macOS cursor over the rendered
    /// video sub-rect. Off by default — the cursor stays visible so
    /// the user can see where they're clicking. Stored via
    /// @AppStorage so the choice persists across launches and
    /// applies to all session windows.
    @AppStorage("RegiHideCursorOverVideo") private var hideCursorOverVideo: Bool = false

    /// Whether the connected device exposes anything the Controls popover can
    /// show (power / clipboard / a web interface). False for PiKVM v1 before
    /// it's connected, which hides the Controls toolbar item entirely.
    private var hasControlCapabilities: Bool {
        !session.availablePowerActions.isEmpty
            || session.capabilities.clipboardSync
            || session.webInterfaceURL != nil
    }

    /// Whether the Controls popover should be openable. Every section inside
    /// self-gates — power buttons only appear once the backend advertises
    /// actions (JetKVM's arrive with its JSON-RPC channel), clipboard shows its
    /// own agent state — so a live connection is the only precondition.
    private var controlsReady: Bool {
        if case .connected = session.state { return true }
        return false
    }

    private var keyboardCaptureBinding: Binding<Bool> {
        Binding(
            // Only show as checked when capture is actually doing
            // something — `userIntent` alone goes true even when
            // accessibility was denied, which leaves the menu showing
            // a misleading checkmark next to a blocked feature. Both
            // .enabled and .suspended are "yes, this will be on as soon
            // as conditions allow"; .awaitingAccessibility / .failed /
            // .disabled aren't.
            get: { capturer.state == .enabled || capturer.state == .suspended },
            set: { newValue in
                Self.afterMenuCloses {
                    if newValue { capturer.enable() } else { capturer.disable() }
                }
            }
        )
    }

    private var pointerLockBinding: Binding<Bool> {
        Binding(
            get: { pointerLock.userIntent },
            set: { newValue in
                Self.afterMenuCloses {
                    if newValue {
                        requestPointerLockEnable()
                    } else {
                        pointerLock.disable()
                    }
                }
            }
        )
    }

    private var hideCursorBinding: Binding<Bool> {
        Binding(
            get: { hideCursorOverVideo },
            set: { newValue in Self.afterMenuCloses { hideCursorOverVideo = newValue } }
        )
    }

    /// Apply a Capture-menu toggle once the menu has closed. Flipping the
    /// only checked item adds or drops the menu's checkmark column, which
    /// changes its width; with the menu pinned against the screen edge,
    /// AppKit's layout then never settles and it throws ("more Layout
    /// Window passes than there are views"). Menu tracking runs the
    /// event-tracking run loop mode, so a default-mode block waits it out.
    private static func afterMenuCloses(_ action: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated(action)
        }
    }

    /// True when keyboard capture is effectively engaged — either
    /// actively running (`.enabled`) or paused because the app isn't
    /// frontmost (`.suspended`, which will re-engage on focus).
    /// `.awaitingAccessibility` / `.failed` don't count: those are
    /// "user asked but the system said no", which the menu shouldn't
    /// signal as a green-lit state in the toolbar.
    private var keyboardCaptureEngaged: Bool {
        capturer.state == .enabled || capturer.state == .suspended
    }

    private var pointerLockEngaged: Bool {
        pointerLock.state == .enabled || pointerLock.state == .suspended
    }

    /// Render `keyboard` + `magicmouse` side-by-side into a single
    /// template NSImage so the macOS toolbar can use it as the menu's
    /// icon. A plain HStack of two SwiftUI Image views *appears* to
    /// work but the toolbar's NSToolbarItem-image extraction grabs
    /// only the first child Image, silently dropping the second —
    /// hence the manual compositing.
    ///
    /// Each half is drawn at full alpha when its lock is engaged,
    /// 40% alpha when not. With `isTemplate = true` the system tints
    /// the result for the current toolbar style and dark/light mode;
    /// the partial alpha reads as a faded version of the same tint.
    ///
    /// Glyphs are drawn at their intrinsic size (after SymbolConfig
    /// scaling) so neither one is squished — `keyboard` is wider
    /// than `magicmouse`, and forcing both into equal squares makes
    /// the keyboard look compressed.
    private static func dualCaptureIcon(
        keyboardEngaged: Bool,
        pointerEngaged: Bool
    ) -> Image {
        let pointSize: CGFloat = 15
        let gap: CGFloat = 2
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        let kbd = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        let mouse = NSImage(systemSymbolName: "magicmouse", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        let kbdSize = kbd?.size ?? .zero
        let mouseSize = mouse?.size ?? .zero
        let canvasWidth = kbdSize.width + gap + mouseSize.width
        let canvasHeight = max(kbdSize.height, mouseSize.height)
        let img = NSImage(
            size: NSSize(width: canvasWidth, height: canvasHeight),
            flipped: false
        ) { _ in
            if let kbd {
                kbd.draw(
                    in: NSRect(
                        x: 0,
                        y: (canvasHeight - kbdSize.height) / 2,
                        width: kbdSize.width,
                        height: kbdSize.height
                    ),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: keyboardEngaged ? 1.0 : 0.4
                )
            }
            if let mouse {
                mouse.draw(
                    in: NSRect(
                        x: kbdSize.width + gap,
                        y: (canvasHeight - mouseSize.height) / 2,
                        width: mouseSize.width,
                        height: mouseSize.height
                    ),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: pointerEngaged ? 1.0 : 0.4
                )
            }
            return true
        }
        img.isTemplate = true
        return Image(nsImage: img)
    }

    // MARK: - Session controls (toolbar, or fullscreenControls in full screen)

    private var captureMenu: some View {
        Menu {
            Toggle(isOn: keyboardCaptureBinding) {
                Label("Keyboard lock", systemImage: "keyboard")
            }
            .accessibilityIdentifier(AXIdentifiers.sessionKeyboardCaptureToggle)
            Toggle(isOn: pointerLockBinding) {
                Label("Pointer lock", systemImage: "cursorarrow.rays")
            }
            .accessibilityIdentifier(AXIdentifiers.sessionPointerLockToggle)
            Divider()
            Toggle(isOn: hideCursorBinding) {
                Label("Hide cursor over video", systemImage: "cursorarrow.slash")
            }
            .accessibilityIdentifier(AXIdentifiers.sessionHideCursorToggle)
        } label: {
            Self.dualCaptureIcon(
                keyboardEngaged: keyboardCaptureEngaged,
                pointerEngaged: pointerLockEngaged
            )
            .accessibilityLabel("Capture")
        }
        .accessibilityIdentifier(AXIdentifiers.sessionCaptureMenu)
        .help("Capture system keyboard shortcuts and/or lock the pointer for relative mouse mode. Optionally hide your local cursor over the video area when you'd rather see only the host's cursor. Keyboard capture requires Accessibility permission.")
    }

    /// Whether Record can start. Reading hasReceivedFirstFrame re-evaluates
    /// this once video flows; by then the first access unit (if H.264) has
    /// been through the tap.
    private var canRecord: Bool {
        controlsReady && session.hasReceivedFirstFrame && SessionCapture.canRecord(session)
    }

    private func saveScreenshot() {
        Task { await capture.saveScreenshot(of: session, host: hostName) }
    }

    private func toggleRecording() {
        if capture.recordingSince != nil {
            capture.stopRecording()
        } else {
            capture.startRecording(session, host: hostName)
        }
    }

    private var screenshotButton: some View {
        Button(action: saveScreenshot) {
            Label("Screenshot", systemImage: "camera")
        }
        .disabled(!session.hasReceivedFirstFrame)
        .help("Save a screenshot to the Desktop (⌥⌘4)")
    }

    private var recordButton: some View {
        let recording = capture.recordingSince != nil
        return Button(action: toggleRecording) {
            Label(recording ? "Stop Recording" : "Record",
                  systemImage: recording ? "stop.circle.fill" : "record.circle")
                .foregroundStyle(recording ? .red : .primary)
        }
        .disabled(!recording && !canRecord)
        .help(recording ? "Stop recording (⌥⌘R)"
              : canRecord ? "Record the video to the Desktop, without re-encoding (⌥⌘R)"
              : "Recording needs H.264 video, which this connection isn't sending")
    }

    private var controlsButton: some View {
        Button {
            showControls.toggle()
        } label: {
            Label("Controls", systemImage: "slider.horizontal.3")
        }
        .accessibilityIdentifier(AXIdentifiers.sessionControlsButton)
        .popover(isPresented: $showControls, arrowEdge: .top) {
            ControlPanel()
                .environment(session)
        }
        .disabled(!controlsReady)
        .help("Power, clipboard sync, and the device's web interface.")
    }

    private var statsButton: some View {
        Button {
            showStats.toggle()
        } label: {
            Label("Stats", systemImage: "chart.line.uptrend.xyaxis")
        }
        .accessibilityIdentifier(AXIdentifiers.sessionStatsButton)
        .popover(isPresented: $showStats, arrowEdge: .top) {
            StatsPanel()
                .environment(session)
        }
        .help("Live network and video diagnostics.")
    }

    /// Full screen hides the menu bar and toolbar outright, so touching the
    /// top edge never covers the host's top row (its own menu bar, on a Mac).
    /// The session controls live behind this handle instead, which shows
    /// while the pointer is near the top edge. A click opens them in a bar
    /// under it, and they stay until it's clicked again (closing on hover-out
    /// would collapse the bar the moment a menu or popover opened).
    private var fullscreenControls: some View {
        VStack(spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { fullscreenBarOpen.toggle() }
            } label: {
                Image(systemName: fullscreenBarOpen ? "chevron.compact.up" : "chevron.compact.down")
                    .font(.system(size: 18, weight: .bold))
                    .frame(width: 64, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(.thickMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.secondary.opacity(0.5), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
            .opacity(fullscreenBarOpen || pointerNearTop ? 1 : 0)
            // Hidden still hit-tests in SwiftUI; it must not eat clicks meant
            // for the host's top row.
            .allowsHitTesting(fullscreenBarOpen || pointerNearTop)
            .animation(.easeOut(duration: 0.15), value: pointerNearTop)
            .help(fullscreenBarOpen ? "Hide session controls" : "Show session controls")

            if fullscreenBarOpen {
                HStack(spacing: 16) {
                    if !MCPHost.shared.connections.isEmpty { MCPAgentMenu() }
                    screenshotButton
                    recordButton
                    captureMenu
                    if hasControlCapabilities { controlsButton }
                    statsButton
                    Divider().frame(height: 18)
                    Button {
                        NSApp.sendAction(#selector(NSWindow.toggleFullScreen(_:)), to: nil, from: nil)
                    } label: {
                        Label("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left")
                    }
                    .help("Exit full screen")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .font(.system(size: 15))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.top, 2)
    }

    /// Tracks `pointerNearTop` from the window's own mouse-moved events
    /// (KVMVideoView's tracking area makes the window send them). Pointer
    /// lock pins the cursor mid-window, so the handle never shows then.
    private func watchPointerNearTop(_ on: Bool) {
        if let monitor = pointerMonitor {
            NSEvent.removeMonitor(monitor)
            pointerMonitor = nil
        }
        guard on else { return }
        pointerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { event in
            if let height = event.window?.contentView?.bounds.height {
                let near = height - event.locationInWindow.y < Self.handleRevealZone
                if near != pointerNearTop { pointerNearTop = near }
            }
            return event
        }
    }

    var body: some View {
        // No StatusStrip in here — it lives in KVMSessionWindow's
        // outer VStack so it stays visible during the
        // ConnectionStatusView overlay's "Receiving video stream…"
        // phase. The overlay only covers the video area then.
        ZStack {
            Color.black.ignoresSafeArea()
            if let err = videoSignalError {
                // Device is reporting an HDMI-side problem (cable
                // loose, host powered off, unsupported mode, …).
                // Frames won't flow; show the placeholder instead of
                // leaving the user staring at a black window.
                NoSignalPlaceholder(error: err)
            } else if let renderer = session.videoRenderer {
                KVMVideoRepresentable(
                    renderer: renderer,
                    session: session,
                    pointerLocked: pointerLock.state == .enabled,
                    hideCursorOverVideo: hideCursorOverVideo
                )
            } else {
                ProgressView("Waiting for video…")
                    .controlSize(.large)
                    .foregroundStyle(.white)
            }
            // Stack of top-of-window banners. Most-severe first.
            VStack(spacing: 8) {
                if let run = runningScript {
                    MCPScriptBanner(run: run)
                }
                if case .kicked = session.state {
                    banner(
                        "Another peer connected to this device — your session was taken over.",
                        background: .red,
                        foreground: .white
                    )
                }
                if case .reconnecting(let attempt) = session.state {
                    banner(
                        "Connection lost — reconnecting (attempt \(attempt))…",
                        background: .orange,
                        foreground: .black
                    )
                }
                if let failsafe = session.failsafe, failsafe.active {
                    banner(
                        "Device is in failsafe mode: \(failsafe.reason)",
                        background: .red,
                        foreground: .white
                    )
                }
                if case .awaitingAccessibility = capturer.state {
                    banner(
                        "Grant Accessibility permission to capture system shortcuts (Cmd+Tab, Cmd+Space, …), then click Capture again.",
                        background: .yellow,
                        foreground: .black
                    )
                }
                if let drop = session.fileDrop {
                    fileDropBanner(drop)
                }
                if case .blockedBySecureInput(let holder) = capturer.state {
                    banner(
                        "Keyboard lock is blocked: macOS Secure Input is active (held by \(holder)), which stops any app from capturing keys. If no password field is focused, it's stuck — log out and back in to clear it.",
                        background: .yellow,
                        foreground: .black
                    )
                }
                Spacer()
            }
            .padding()
        }
        .toolbar {
            // Full screen hides the toolbar; fullscreenControls stands in.
            if !isFullscreen {
                // In the toolbar rather than over the video: it stays up for
                // as long as a client is connected.
                if !MCPHost.shared.connections.isEmpty {
                    ToolbarItem(placement: .primaryAction) { MCPAgentMenu() }
                }
                ToolbarItem(placement: .primaryAction) {
                    ControlGroup {
                        screenshotButton
                        recordButton
                    }
                }
                ToolbarItem(placement: .primaryAction) { captureMenu }
                if hasControlCapabilities {
                    ToolbarItem(placement: .primaryAction) { controlsButton }
                }
                ToolbarItem(placement: .primaryAction) { statsButton }
            }
        }
        .overlay(alignment: .top) {
            if isFullscreen { fullscreenControls }
        }
        .onChange(of: isFullscreen) {
            fullscreenBarOpen = false
            pointerNearTop = false
            watchPointerNearTop(isFullscreen)
        }
        // Publish actions for the app-wide File menu (RegiCommands).
        // While this window is focused, the menu shows session
        // commands (Controls / Connection Stats); when the hosts
        // window or no window is focused, the menu falls back to
        // "Add Host…". The standard close-window action (⌘W) tears
        // the session down via .onDisappear, so no explicit
        // Disconnect entry is needed.
        .focusedSceneValue(\.sessionActions, SessionActions(
            canShowControls: hasControlCapabilities && controlsReady,
            toggleControls: { showControls.toggle() },
            toggleStats: { showStats.toggle() },
            saveScreenshot: saveScreenshot,
            canRecord: canRecord,
            isRecording: capture.recordingSince != nil,
            toggleRecording: toggleRecording
        ))
        .overlay(alignment: .bottomTrailing) {
            CaptureIndicator(capture: capture).padding(12)
        }
        // A recording ends with its connection; a reconnect is a new stream.
        .onChange(of: controlsReady) { _, connected in
            if !connected { capture.stopRecording() }
        }
        .onAppear {
            // Wire capturer event handlers into the same Session methods
            // KVMVideoView calls when the tap isn't installed. Same
            // contract: keyCode is the macOS Carbon virtual keycode.
            // Each handler also feeds HostKeyDetector so the ⌃⌥ release
            // chord works while keyboard-lock is on (the trapped case
            // — with keyboard-lock off, the user can already exit
            // pointer-lock via Cmd+Tab → focus loss → auto-suspend).
            capturer.onKeyDown = { [session, hostKey] keyCode in
                hostKey.didKeyDown(keyCode)
                session.sendKeypress(virtualKeyCode: keyCode, pressed: true, source: .eventTap)
            }
            capturer.onKeyUp = { [session, hostKey] keyCode in
                hostKey.didKeyUp(keyCode)
                session.sendKeypress(virtualKeyCode: keyCode, pressed: false, source: .eventTap)
            }
            capturer.onFlagsChanged = { [session] keyCode, rawFlags in
                session.handleFlagsChanged(virtualKeyCode: keyCode, rawFlags: rawFlags,
                                           source: .eventTap)
            }
            capturer.onModifierFlagsChanged = { [hostKey] flags in
                hostKey.didChangeFlags(flags)
            }
            // When capture pauses (focus loss or user toggling off
            // mid-keystroke), release any modifiers the tracker thinks
            // are held on the host. Without this, e.g. a Cmd-down sent
            // before a focus-out and a Cmd-up that the system swallowed
            // would leave the host with a stuck Cmd modifier.
            capturer.onSuspend = { [session, hostKey] in
                session.releaseAllHeldModifiers()
                hostKey.reset()
            }
            hostKey.onTriggered = { [pointerLock] in
                guard pointerLock.state == .enabled else { return }
                pointerLock.disable()
            }
            // Second feed path: an NSEvent local monitor catches
            // keyboard events delivered through the standard responder
            // chain — the path used when keyboard-lock is off (CGEventTap
            // not installed). When keyboard-lock IS on, events are
            // swallowed at the session-level tap before they reach the
            // WindowServer, so the monitor doesn't double-fire.
            keyboardMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.flagsChanged, .keyDown, .keyUp]
            ) { [hostKey] event in
                switch event.type {
                case .flagsChanged:
                    hostKey.didChangeFlags(event.modifierFlags)
                case .keyDown:
                    hostKey.didKeyDown(event.keyCode)
                case .keyUp:
                    hostKey.didKeyUp(event.keyCode)
                default:
                    break
                }
                return event
            }
            // Release held modifiers whenever we lose focus, not only when
            // keyboard capture suspends.
            //
            // `capturer.onSuspend` above covers the capture-on case, but
            // capture is off by default and then nothing fired: ⌘Tab away and
            // the ⌘-up is delivered to the app you switched to, never to us,
            // so the host keeps ⌘ held. ModifierTracker now re-synchronises
            // from the event flags, which stops the *inversion* that followed —
            // but only this releases the key already stranded on the host.
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil, queue: .main
            ) { [session, hostKey] _ in
                MainActor.assumeIsolated {
                    session.releaseAllHeldModifiers()
                    hostKey.reset()
                }
            }
        }
        // A script pauses local input; give the cursor and the system
        // shortcuts back so the user can reach the banner's Stop.
        .onChange(of: runningScript != nil) { _, running in
            if running { pointerLock.disable() }
            capturer.passThrough = running
        }
        .onDisappear {
            capture.stopRecording()
            capturer.disable()
            pointerLock.disable()
            hostKey.reset()
            if let monitor = keyboardMonitor {
                NSEvent.removeMonitor(monitor)
                keyboardMonitor = nil
            }
            watchPointerNearTop(false)
            if let observer = resignObserver {
                NotificationCenter.default.removeObserver(observer)
                resignObserver = nil
            }
        }
    }

    /// An MCP client's `run_script` on this session, if one is running.
    private var runningScript: ScriptRun? {
        MCPHost.shared.scripts.values.first { $0.open.session === session }
    }

    private func requestPointerLockEnable() {
        if UserDefaults.standard.bool(forKey: Self.skipPointerLockConfirmKey) {
            pointerLock.enable()
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Lock pointer to JetKVM?")
        alert.informativeText = String(localized: """
            Your cursor will be hidden and pinned to this window, and mouse \
            movement sent as relative deltas to the device.

            To release the lock, press and hold ⌃⌥ (Control + Option) for half \
            a second.
            """)
        alert.alertStyle = .informational
        alert.addButton(withTitle: String(localized: "Lock pointer"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let checkbox = NSButton(
            checkboxWithTitle: String(localized: "Don't show this again"),
            target: nil,
            action: nil
        )
        checkbox.state = .off
        alert.accessoryView = checkbox
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if checkbox.state == .on {
            UserDefaults.standard.set(true, forKey: Self.skipPointerLockConfirmKey)
        }
        pointerLock.enable()
    }

    /// Top-of-window banner used for kicked / failsafe / accessibility
    /// states. All read better as a pinned strip than a popup, so we
    /// stack them at the top of the video view. Takes LocalizedStringKey
    /// (not String) so the Text initializer goes through the
    /// auto-localizing path — call sites pass string literals which
    /// Swift infers to the right type.
    private func banner(_ text: LocalizedStringKey, background: Color, foreground: Color) -> some View {
        Text(text)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background)
            .foregroundStyle(foreground)
            .cornerRadius(6)
    }

    /// Progress of files dropped on the video for OS Services, then how it
    /// ended (the backend clears that after a few seconds).
    private func fileDropBanner(_ drop: FileDropStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let outcome = drop.outcome {
                Text(outcome)
            } else {
                HStack {
                    Text("Sending ^[\(drop.items.count) file](inflect: true) to the host's Downloads folder…")
                    Spacer()
                    Button("Cancel All") { session.cancelFileDrop() }
                }
                // A big drop scrolls instead of pushing the banner down the
                // whole window.
                if drop.items.count > 6 {
                    ScrollView { fileDropRows(drop.items) }.frame(height: 150)
                } else {
                    fileDropRows(drop.items)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Muted: progress, not a warning like the banners above.
        .background(Color(white: 0.18).opacity(0.92))
        .foregroundStyle(.white)
        .cornerRadius(6)
    }

    private func fileDropRows(_ items: [FileDropStatus.Item]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items) { item in
                HStack(spacing: 8) {
                    Text(item.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 190, alignment: .leading)
                    fileDropItemState(item)
                        .frame(width: 140, alignment: .leading)
                    Spacer()
                    if item.state == .pending {
                        Button {
                            session.cancelFileDrop(item: item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.7))
                        .help("Don't send this file")
                        .accessibilityLabel("Cancel \(item.name)")
                    }
                }
                .font(.callout)
            }
        }
    }

    @ViewBuilder
    private func fileDropItemState(_ item: FileDropStatus.Item) -> some View {
        switch item.state {
        case .pending where item.sentBytes > 0:
            ProgressView(value: Double(item.sentBytes), total: Double(max(item.size, 1)))
        case .pending:
            Text("Queued").foregroundStyle(.white.opacity(0.6))
        case .sent:
            Text("Sent").foregroundStyle(.white.opacity(0.6))
        case .cancelled:
            Text("Cancelled").foregroundStyle(.white.opacity(0.6))
        case .failed(let why):
            Text("Failed: \(why)").lineLimit(1)
        }
    }

    /// Trimmed video error string suitable as a "we know there's no
    /// signal, don't bother spinning" trigger. Mirrors what the
    /// StatusStrip already shows in red.
    private var videoSignalError: String? {
        guard let raw = session.videoState?.error, !raw.isEmpty else { return nil }
        return raw
    }
}

/// Inline placeholder shown over the video area when the JetKVM
/// reports an HDMI-side problem (no signal, no lock, unsupported
/// mode). Frames won't be flowing, so the user gets actionable
/// guidance instead of a black window with a stalled spinner.
/// Modeled on the JetKVM web frontend's "HDMI signal error" card.
private struct NoSignalPlaceholder: View {
    let error: String
    @Environment(Session.self) private var session
    @State private var waking = false

    private var humanReadableError: String {
        error.replacingOccurrences(of: "_", with: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 48))
                .foregroundStyle(.yellow)
            Text("HDMI signal error detected.")
                .font(.title3.bold())
            VStack(alignment: .leading, spacing: 6) {
                bullet("A loose or faulty HDMI connection")
                bullet("Incompatible resolution or refresh rate settings")
                bullet("The connected computer is powered off or asleep")
                bullet("Issues with the source device's HDMI output")
            }
            .font(.callout)
            Text(verbatim: "Reported state: \(humanReadableError)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            // Same gate as the web UI: only "no_signal" can be a sleeping host.
            if error == "no_signal" && session.canWakeHost {
                Button {
                    waking = true
                    Task {
                        await session.wakeHost()
                        waking = false
                    }
                } label: {
                    Label(waking ? "Trying to wake…" : "Try to wake", systemImage: "power")
                }
                .disabled(waking)
            }
        }
        .padding(28)
        .frame(maxWidth: 460, alignment: .leading)
        .background(
            Color(NSColor.windowBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12)
        )
        .shadow(radius: 16)
    }

    private func bullet(_ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•")
            Text(text)
        }
    }
}

private struct KVMVideoRepresentable: NSViewRepresentable {
    /// The renderer to embed, built by the active backend.
    let renderer: any KVMVideoRenderer
    let session: Session
    let pointerLocked: Bool
    let hideCursorOverVideo: Bool

    private func attach(to view: KVMVideoView) {
        view.attach(renderer: renderer)
    }

    func makeNSView(context: Context) -> KVMVideoView {
        let view = KVMVideoView()
        view.setSession(session)
        view.pointerLocked = pointerLocked
        view.hideCursorOverVideo = hideCursorOverVideo
        attach(to: view)
        return view
    }

    func updateNSView(_ nsView: KVMVideoView, context: Context) {
        nsView.setSession(session)
        nsView.pointerLocked = pointerLocked
        nsView.hideCursorOverVideo = hideCursorOverVideo
        attach(to: nsView)
        // SwiftUI re-runs updateNSView whenever observed Session
        // state changes. Tell the NSView to reconsider its
        // cursor-rect hide condition (videoState.error may have
        // appeared/cleared, or the user toggled hideCursorOverVideo
        // in the toolbar settings menu).
        nsView.refreshCursorRects()
    }

    static func dismantleNSView(_ nsView: KVMVideoView, coordinator: ()) {
        nsView.detach()
    }
}
