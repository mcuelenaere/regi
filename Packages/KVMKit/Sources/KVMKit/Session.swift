// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import os
import KVMCore
import JetKVMKit
import PiKVMKit
import VNCKit
import RDPBackendKit
import Observation
import OSLog

private let log = Logger(subsystem: "app.regi.mac", category: "session")

/// Device-agnostic session façade the App layer binds to. Holds the
/// active `KVMBackend` (selected by `DeviceKind`) and forwards reads and
/// input to it. Kept as a single concrete `@Observable` type — rather
/// than exposing the backend protocol directly — because SwiftUI's
/// Observation tracks concrete `@Observable` types, not protocol
/// existentials; reads of `backend.state` etc. through these computed
/// properties are still tracked transitively because the concrete
/// backends are themselves `@Observable`.
///
/// JetKVM-only control-plane surface (video/USB state, ATX, clipboard) is
/// resolved by down-casting to `JetKVMBackend`; on other backends those
/// reads return neutral defaults and the App layer hides the
/// corresponding UI via `capabilities`.
@MainActor
@Observable
public final class Session {
    /// Shared connection-state vocabulary. Kept as `Session.State` so
    /// existing App-layer references (`Session.State.Phase`, the
    /// `session.state` switches) compile unchanged.
    public typealias State = KVMState

    /// The live backend for the current/last connection. Reassigned
    /// when connecting to a different device kind; reused across
    /// reconnects and password retries for the same kind.
    private var backend: (any KVMBackend)?

    public init() {}

    // MARK: - Observable state (forwarded)

    public var state: State { backend?.state ?? .idle }
    /// The renderer for the live video — a WebRTC renderer (JetKVM, PiKVM) or a
    /// local one (VNC), built by the active backend. Nil before video arrives.
    /// The view embeds `videoRenderer.view` and never sees the pipeline behind it.
    public var videoRenderer: (any KVMVideoRenderer)? { backend?.videoRenderer }
    public var hasReceivedFirstFrame: Bool { backend?.hasReceivedFirstFrame ?? false }
    public var capabilities: KVMCapabilities { backend?.capabilities ?? .none }
    public var latestStats: ConnectionStats? { backend?.latestStats }
    public var statsHistory: [ConnectionStats] { backend?.statsHistory ?? [] }
    public var remoteCursor: RemoteCursor? { backend?.remoteCursor }
    public var supportsDynamicDesktopResize: Bool { backend?.supportsDynamicDesktopResize ?? false }

    public func setPreferredDesktopSize(width: Int, height: Int) {
        backend?.setPreferredDesktopSize(width: width, height: height)
    }

    // MARK: - JetKVM-only state (neutral defaults elsewhere)

    public var rpcReady: Bool { jetKVM?.rpcReady ?? false }
    public var videoState: VideoState? { jetKVM?.videoState }
    public var usbState: String? { jetKVM?.usbState }
    /// The JetKVM's firmware version, from signaling.
    public var firmwareVersion: String? { jetKVM?.deviceMetadata?.deviceVersion }
    /// The JetKVM's hardware id from `/device`, once authenticated. The
    /// same value it advertises as its mDNS `id`.
    public var deviceID: String? { jetKVM?.device?.deviceID }
    public var streamQualityFactor: Double? { jetKVM?.streamQualityFactor }
    public var failsafe: FailsafeModeNotification? { jetKVM?.failsafe }
    public var canWakeHost: Bool {
        jetKVM?.deviceMetadata?.firmwareIsAtLeast(JetKVMBackend.wakeHostMinVersion) == true
    }

    /// Nudge a sleeping host through the JetKVM's wake HID device.
    public func wakeHost() async {
        await jetKVM?.wakeHostRPC()
    }

    /// The text-only clipboard: VNC's, RDP's, or a JetKVM's OS Services one while
    /// it is available.
    /// The App-layer `TextClipboardSyncManager` binds to it.
    public var textClipboard: TextClipboard? {
        if let vnc = backend as? VNCBackend { return vnc.textClipboard }
        if let rdp = backend as? RDPBackend { return rdp.textClipboard }
        return jetKVM?.textClipboard.isAvailable == true ? jetKVM?.textClipboard : nil
    }

    /// Whether files dropped on the video can go to the host (JetKVM OS
    /// Services, into the host's Downloads folder).
    public var canDropFiles: Bool { jetKVM?.canDropFiles ?? false }
    public var fileDrop: FileDropStatus? { jetKVM?.fileDrop }
    public func dropFiles(_ urls: [URL]) { jetKVM?.dropFiles(urls) }
    public func cancelFileDrop() { jetKVM?.cancelFileDrop() }
    public func cancelFileDrop(item id: Int) { jetKVM?.cancelFileDrop(item: id) }

    /// Whether the host currently offers a shell (JetKVM OS Services or RDP `rdpty`).
    public var canOpenTerminal: Bool {
        if let jetKVM { return jetKVM.canOpenGuestTerminal }
        if let rdp { return rdp.canOpenGuestTerminal }
        return false
    }

    /// Maximum concurrent host shells supported by the active backend.
    public var terminalLimit: Int {
        if let rdp { return rdp.guestTerminalLimit }
        return 4
    }

    /// A new shell on the host, as its desktop user.
    public func openTerminal() async throws -> GuestTerminal {
        if let jetKVM { return try await jetKVM.openGuestTerminal() }
        if let rdp { return try await rdp.openGuestTerminal() }
        throw GuestTerminalError.unavailable
    }

    // MARK: - Power control (backend-agnostic)

    /// Power actions the active backend can perform right now — empty when it
    /// has none, so the App hides the Power section. The App renders one button
    /// per action and switches display copy on the case.
    public var availablePowerActions: [KVMPowerAction] { backend?.availablePowerActions ?? [] }
    /// Front-panel power-LED state, or nil when the backend can't report it.
    public var powerIndicator: Bool? { backend?.powerIndicator }
    /// False when the ATX board has stopped reporting (JetKVM only).
    public var powerBoardResponding: Bool { backend?.powerBoardResponding ?? true }

    // MARK: - Device web interface

    /// The connected device's own browser-based admin UI, or nil when the
    /// device family has none (VNC) or nothing is connected. The App opens it
    /// in the default browser rather than reimplementing those settings.
    public var webInterfaceURL: URL? { backend?.webInterfaceURL }

    /// Perform a power action on the active backend. No-op when the backend
    /// doesn't support it.
    public func sendPowerAction(_ action: KVMPowerAction) async throws {
        try await backend?.sendPowerAction(action)
    }

    /// Down-cast to the JetKVM backend. The read of `backend` keeps
    /// Observation tracking intact for the forwarded properties above.
    private var jetKVM: JetKVMBackend? { backend as? JetKVMBackend }
    private var rdp: RDPBackend? { backend as? RDPBackend }

    // MARK: - Lifecycle

    /// Connect to a device. Selects the backend from `endpoint.kind`,
    /// reusing the existing instance when the kind is unchanged so
    /// reconnect / password-retry flows keep their transport state.
    public func connect(endpoint: DeviceEndpoint, password: String? = nil) async {
        let active = makeBackend(for: endpoint.kind)
        await active.connect(endpoint: endpoint, password: password)
    }

    public func disconnect() async {
        await backend?.disconnect()
    }

    /// Called by KVMVideoView when its renderer reports a non-zero
    /// video size — i.e. frames have actually started rendering.
    public func markFirstFrameReceived() {
        backend?.markFirstFrameReceived()
    }

    private func makeBackend(for kind: DeviceKind) -> any KVMBackend {
        switch kind {
        case .jetKVM:
            let b = (backend as? JetKVMBackend) ?? JetKVMBackend()
            backend = b
            return b
        case .piKVM:
            let b = (backend as? PiKVMBackend) ?? PiKVMBackend()
            backend = b
            return b
        case .vnc:
            let b = (backend as? VNCBackend) ?? VNCBackend()
            backend = b
            return b
        case .rdp:
            let b = (backend as? RDPBackend) ?? RDPBackend()
            backend = b
            return b
        }
    }

    // MARK: - Input (forwarded)

    /// While true, this Mac's keyboard and mouse don't reach the host: an
    /// automation client is driving it, and a stray key or click would change
    /// what it sees. Input sent inside `Session.$isAutomation.withValue(true)`
    /// still goes through. Key releases always do, so a key the user held
    /// when this was set can still be let go. The gate is here rather than in
    /// the views so every local input path is covered.
    @ObservationIgnored public var localInputSuspended = false

    /// Marks input as the automation's own; see `localInputSuspended`.
    @TaskLocal public static var isAutomation = false

    private var acceptsInput: Bool { !localInputSuspended || Self.isAutomation }

    public func sendKeypress(virtualKeyCode keyCode: UInt16, pressed: Bool, source: KeyEventSource) {
        guard acceptsInput || !pressed else { return }
        backend?.sendKeypress(virtualKeyCode: keyCode, pressed: pressed, source: source)
    }

    /// `rawFlags` is `NSEvent.modifierFlags.rawValue` or
    /// `CGEvent.flags.rawValue`. It is required rather than optional because
    /// the modifier's state must be read from it: inferring state by toggling
    /// breaks permanently the first time a transition happens outside our
    /// window, such as releasing ⌘ after ⌘Tab.
    public func handleFlagsChanged(virtualKeyCode keyCode: UInt16, rawFlags: UInt64,
                                   source: KeyEventSource) {
        // Dropped whole while suspended: the next one after carries the full
        // flags and the tracker re-synchronises from them.
        guard acceptsInput else { return }
        backend?.handleFlagsChanged(virtualKeyCode: keyCode, rawFlags: rawFlags, source: source)
    }

    /// Skipped while suspended: what is held then is the automation's, and it
    /// lets go of it itself (the local window losing focus mid-script must
    /// not release a modifier a script is holding).
    public func releaseAllHeldModifiers() {
        guard acceptsInput else { return }
        backend?.releaseAllHeldModifiers()
    }

    /// Outbound input trace.
    ///
    /// Debug-level, so it costs nothing until someone runs
    /// `log stream --predicate 'subsystem == "app.regi.input"'`. It exists
    /// because when the target reports something unexpected, the first
    /// question is always whether Regi sent it — and answering that from the
    /// outside is guesswork.
    static let inputTrace = Logger(subsystem: "app.regi.input", category: "outbound")

    /// The last absolute position sent to the host, in normalized
    /// `AbsolutePointer` units, whoever sent it — the local mouse or an
    /// automation client — so the latter can act "at the current position".
    /// Not observed: it changes at pointer rate and no view reads it.
    @ObservationIgnored public private(set) var lastPointer: (x: Int32, y: Int32)?

    public func sendPointerMotion(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) {
        guard acceptsInput else { return }
        Self.inputTrace.debug("motion x=\(normalizedX) y=\(normalizedY) buttons=\(buttons.rawValue)")
        lastPointer = (normalizedX, normalizedY)
        backend?.sendPointerMotion(normalizedX: normalizedX, normalizedY: normalizedY, buttons: buttons)
    }

    public func sendPointerButtonChange(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) {
        guard acceptsInput else { return }
        Self.inputTrace.debug("button x=\(normalizedX) y=\(normalizedY) buttons=\(buttons.rawValue)")
        lastPointer = (normalizedX, normalizedY)
        backend?.sendPointerButtonChange(normalizedX: normalizedX, normalizedY: normalizedY, buttons: buttons)
    }

    public func sendMouseRelative(dx: Int8, dy: Int8, buttons: MouseButtons) {
        guard acceptsInput else { return }
        Self.inputTrace.debug("relative dx=\(dx) dy=\(dy) buttons=\(buttons.rawValue)")
        backend?.sendMouseRelative(dx: dx, dy: dy, buttons: buttons)
    }

    public func sendWheelReport(wheelY: Int8, wheelX: Int8) {
        guard acceptsInput else { return }
        backend?.sendWheelReport(wheelY: wheelY, wheelX: wheelX)
    }

    // MARK: - Bandwidth gate (forwarded)

    public func pauseVideo() { backend?.pauseVideo() }
    public func resumeVideo() { backend?.resumeVideo() }
}
