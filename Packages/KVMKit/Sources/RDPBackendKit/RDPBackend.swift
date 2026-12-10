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
    public var capabilities: KVMCapabilities { .none }
    // ponytail: no stats yet; the panel shows dashes.
    public var latestStats: ConnectionStats? { nil }
    public var statsHistory: [ConnectionStats] { [] }

    private let presenter = VideoFramePresenter()
    @ObservationIgnored private let tokens = EntraTokens()
    @ObservationIgnored private var core: RDPCoreSession?
    /// Bumped by every connect and disconnect, so callbacks from an older core are dropped.
    @ObservationIgnored private var generation = 0

    public init() {}

    public func connect(endpoint: DeviceEndpoint, password: String?) async {
        await teardown()
        guard let password, !password.isEmpty else {
            state = .awaitingPassword
            return
        }
        let generation = generation
        let presenter = presenter
        state = .connecting(.authenticating)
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
    }

    private func accessToken(for request: RDPCoreSession.TokenRequest, generation: Int) async -> String? {
        guard generation == self.generation else { return nil }
        return await tokens.accessToken(for: request)
    }

    private func teardown() async {
        generation += 1
        tokens.cancelSignIn()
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

    // Not wired to the core yet: the session is view-only.
    public func sendKeypress(virtualKeyCode: UInt16, pressed: Bool, source: KeyEventSource) {}
    public func handleFlagsChanged(virtualKeyCode: UInt16, rawFlags: UInt64, source: KeyEventSource) {}
    public func releaseAllHeldModifiers() {}
    public func sendPointerMotion(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) {}
    public func sendPointerButtonChange(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) {}
    public func sendMouseRelative(dx: Int8, dy: Int8, buttons: MouseButtons) {}
    public func sendWheelReport(wheelY: Int8, wheelX: Int8) {}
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
