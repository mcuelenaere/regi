// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import Foundation
import KVMCore
import Observation

/// Remote Desktop backend for hosts imported from a .rdp file, through the
/// Rust core (`RDPCoreSession`). Azure Virtual Desktop hosts sign in to the
/// gateway with Microsoft Entra (`EntraTokens`) and to Windows with the
/// password. Frames arrive whole and are presented locally, as VNC's are.
/// Reached through `Session` for `DeviceKind.rdp`.
@MainActor
@Observable
public final class RDPBackend: KVMBackend {
    public private(set) var state: KVMState = .idle
    public var videoRenderer: (any KVMVideoRenderer)? { renderer }
    @ObservationIgnored private lazy var renderer = LocalVideoRenderer(source: presenter)
    public private(set) var hasReceivedFirstFrame = false
    public var capabilities: KVMCapabilities { KVMCapabilities(clipboardSync: true) }
    /// Text copy and paste through the host's clipboard.
    public let textClipboard = TextClipboard()
    // ponytail: no stats yet; the panel shows dashes.
    public var latestStats: ConnectionStats? { nil }
    public var statsHistory: [ConnectionStats] { [] }

    private let presenter = VideoFramePresenter()
    @ObservationIgnored private let tokens = EntraTokens()
    @ObservationIgnored private var core: RDPCoreSession?
    /// Bumped by every connect and disconnect, so callbacks from an older core are dropped.
    @ObservationIgnored private var generation = 0
    /// Keys and modifiers held down, to drop OS auto-repeat and release them on focus loss.
    @ObservationIgnored private var heldKeys: Set<UInt16> = []
    @ObservationIgnored private var heldModifiers: Set<UInt16> = []
    /// The host's clipboard text, as last copied there or written by a script.
    @ObservationIgnored private var remoteClipboardText: String?

    public init() {
        textClipboard.supportsUTF8 = true
        textClipboard.onLocalText = { [weak self] text in
            guard let text, !text.isEmpty else { return }
            self?.core?.setClipboardText(text)
        }
        textClipboard.onReadRemote = { [weak self] in self?.remoteClipboardText }
        textClipboard.onWriteRemote = { [weak self] text in
            guard let self, let core, case .connected = state else { throw ClipboardError("not connected") }
            core.setClipboardText(text)
            remoteClipboardText = text
        }
    }

    public func connect(endpoint: DeviceEndpoint, password: String?) async {
        await teardown()
        guard let password, !password.isEmpty else {
            state = .awaitingPassword
            return
        }
        let generation = generation
        let presenter = presenter
        state = .connecting(.authenticating)
        tokens.account = endpoint.username ?? ""
        let size = Self.desktopSize()
        core = RDPCoreSession(
            rdpFile: endpoint.connectionFile ?? "",
            username: endpoint.username ?? "",
            password: password,
            width: size.width,
            height: size.height,
            handlers: .init(
                state: { [weak self] state in
                    Task { @MainActor in self?.coreChanged(to: state, generation: generation) }
                },
                frame: { bgra, width, height in
                    presenter.present(source: bgra, width: width, height: height, sourceBytesPerRow: width * 4)
                },
                clipboardText: { [weak self] text in
                    Task { @MainActor in self?.remoteCopied(text, generation: generation) }
                },
                token: { [weak self] request in
                    let backend = self
                    return waitFor { await backend?.accessToken(for: request, generation: generation) }
                }
            )
        )
    }

    public func disconnect() async {
        await teardown()
        state = .idle
    }

    public func markFirstFrameReceived() {
        hasReceivedFirstFrame = true
    }

    /// IronRDP reconnects by itself after a drop, so a disconnect is final.
    private func coreChanged(to coreState: RDPCoreSession.State, generation: Int) {
        guard generation == self.generation else { return }
        switch coreState {
        case .connecting:
            switch state {
            case .connected, .reconnecting: state = .reconnecting(attempt: 1)
            default: state = .connecting(.authenticating)
            }
        case .connected:
            state = .connected
        case .disconnected(let reason):
            state = .failed(reason ?? "Disconnected")
        }
        // ponytail: available while connected, also when the host turned clipboard redirection off;
        // writes then go nowhere. Track CLIPRDR's on_ready if that needs telling apart.
        textClipboard.isAvailable = state == .connected
    }

    private func remoteCopied(_ text: String, generation: Int) {
        guard generation == self.generation else { return }
        remoteClipboardText = text
        textClipboard.onRemoteText?(text)
    }

    private func accessToken(for request: RDPCoreSession.TokenRequest, generation: Int) async -> String? {
        guard generation == self.generation else { return nil }
        return await tokens.accessToken(for: request)
    }

    private func teardown() async {
        generation += 1
        tokens.cancelSignIn()
        heldKeys.removeAll()
        heldModifiers.removeAll()
        textClipboard.isAvailable = false
        remoteClipboardText = nil
        guard let core else { return }
        self.core = nil
        // Off the main actor: closing waits for the core's callbacks, and a
        // token request may be waiting for the main actor.
        await Task.detached { core.close() }.value
    }

    /// Set before connecting, because resizing afterwards forced a reconnect
    /// on AVD: the main screen's size in points, so a full-screen window shows
    /// the desktop 1:1.
    private static func desktopSize() -> (width: UInt16, height: UInt16) {
        let screen = NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080)
        return (UInt16(clamping: Int(screen.width) / 4 * 4), UInt16(clamping: Int(screen.height)))
    }

    // MARK: - Input and video gate

    // Keys go as scancodes, so Windows applies its own layout. Held keys and
    // modifiers are tracked as VNCBackend does; see the comments there.
    public func sendKeypress(virtualKeyCode keyCode: UInt16, pressed: Bool, source _: KeyEventSource) {
        if pressed {
            // Windows repeats a held key itself.
            guard heldKeys.insert(keyCode).inserted else { return }
        } else {
            heldKeys.remove(keyCode)
        }
        key(keyCode, down: pressed)
    }

    public func handleFlagsChanged(virtualKeyCode keyCode: UInt16, rawFlags: UInt64, source _: KeyEventSource) {
        let pressed: Bool
        if let bit = ModifierTracker.deviceFlagBit(forKeyCode: keyCode) {
            pressed = rawFlags & bit != 0
            guard pressed != heldModifiers.contains(keyCode) else { return }
        } else {
            pressed = !heldModifiers.contains(keyCode)
        }
        if pressed { heldModifiers.insert(keyCode) } else { heldModifiers.remove(keyCode) }
        key(keyCode, down: pressed)
    }

    public func releaseAllHeldModifiers() {
        let held = heldModifiers.union(heldKeys)
        heldModifiers.removeAll()
        heldKeys.removeAll()
        held.forEach { key($0, down: false) }
    }

    private func key(_ keyCode: UInt16, down: Bool) {
        guard let scancode = XTScancode.byVirtualKeyCode[keyCode] else { return }
        core?.key(scancode, down: down)
    }

    public func sendPointerMotion(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) {
        core?.pointer(x: normalizedX, y: normalizedY, buttons: buttons)
    }

    public func sendPointerButtonChange(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) {
        core?.pointer(x: normalizedX, y: normalizedY, buttons: buttons)
    }

    // ponytail: pointer lock (relative motion) does nothing yet; a Windows
    // desktop takes absolute positions. Fold deltas into a position, as
    // VNCBackend does, if relative mode turns out to be needed.
    public func sendMouseRelative(dx: Int8, dy: Int8, buttons: MouseButtons) {}

    public func sendWheelReport(wheelY: Int8, wheelX: Int8) {
        core?.wheel(vertical: wheelY, horizontal: wheelX)
    }

    // The core can't pause the stream; frames keep coming while hidden.
    public func pauseVideo() {}
    public func resumeVideo() {}
}

/// Runs `work` and waits for it on the calling thread, which must be one of
/// the core's: never the main thread or a Swift concurrency one.
private func waitFor<T>(_ work: @escaping @Sendable () async -> T?) -> T? {
    let slot = Slot<T>()
    let done = DispatchSemaphore(value: 0)
    Task {
        slot.value = await work()
        done.signal()
    }
    done.wait()
    return slot.value
}

private final class Slot<T>: @unchecked Sendable {
    var value: T?
}
