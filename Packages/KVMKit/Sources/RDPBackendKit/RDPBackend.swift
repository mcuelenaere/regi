// SPDX-License-Identifier: AGPL-3.0-or-later

import Accelerate
import AppKit
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import KVMCore
import Observation
import OSLog
import RDPKit
import RDPKitAVD

private let log = Logger(subsystem: "app.regi.mac", category: "rdp")

/// Remote Desktop backend for hosts imported from a .rdp file, built on
/// `RDPKit` and `RDPKitAVD`. Azure Virtual Desktop hosts sign in to the
/// gateway with Microsoft Entra (`EntraTokens`) and to Windows with the
/// password. Frames arrive decoded via `RDPFrameDecodeQueue` and are presented
/// locally through `VideoFramePresenter`, as VNC's are.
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
    public private(set) var latestStats: ConnectionStats?
    public private(set) var statsHistory: [ConnectionStats] = []
    public private(set) var remoteCursor: RemoteCursor?
    public var supportsDynamicDesktopResize: Bool { true }

    private static let maxStatsHistory = 60

    private let presenter = VideoFramePresenter()
    @ObservationIgnored private let tokens = EntraTokens()
    @ObservationIgnored private var activeRun: ActiveRun?
    @ObservationIgnored private var inputSession: RDPInputSession?
    @ObservationIgnored private var displayControlSession: RDPDisplayControlSession?
    @ObservationIgnored private var clipboardSession: RDPClipboardSession?
    @ObservationIgnored private let pointerMapper = RDPPointerMapper()
    @ObservationIgnored private var preferredDesktopSize: (width: UInt32, height: UInt32)?
    @ObservationIgnored private var lastRequestedDesktopSize: (width: UInt32, height: UInt32)?
    @ObservationIgnored private var resizeDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var statsCounters: RDPStatsCounters?
    @ObservationIgnored private var statsAnchor: (time: Date, snapshot: RDPStatsCounters.Snapshot)?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var currentConnectionType: ConnectionType = .host
    /// Bumped by every connect, reconnect, and disconnect, so callbacks from an older run are dropped.
    @ObservationIgnored private var generation = 0
    /// Keys and modifiers held down, to drop OS auto-repeat and release them on focus loss.
    @ObservationIgnored private var heldKeys: Set<UInt16> = []
    @ObservationIgnored private var heldModifiers: Set<UInt16> = []
    /// Last local clipboard text (with macOS `\n` endings), re-published after reconnect.
    @ObservationIgnored private var localClipboardText: String?
    /// The host's clipboard text, as last copied there or written by a script.
    @ObservationIgnored private var remoteClipboardText: String?

    // Reconnect bookkeeping, mirroring VNCBackend.
    @ObservationIgnored private var lastEndpoint: DeviceEndpoint?
    @ObservationIgnored private var lastPassword: String?
    @ObservationIgnored private var hasBeenConnectedThisSession = false
    @ObservationIgnored private var reconnectAttempt = 0
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var autoReconnectCookie: RDPAutoReconnectCookie?

    public init() {
        textClipboard.supportsUTF8 = true
        textClipboard.onLocalText = { [weak self] text in
            guard let self else { return }
            guard let text, !text.isEmpty else {
                self.localClipboardText = nil
                return
            }
            self.localClipboardText = text
            self.clipboardSession?.publishLocalUnicodeText(RDPClipboardText.toWindows(text))
        }
        textClipboard.onReadRemote = { [weak self] in self?.remoteClipboardText }
        textClipboard.onWriteRemote = { [weak self] text in
            guard let self, let clipboardSession, case .connected = state else {
                throw ClipboardError("not connected")
            }
            self.localClipboardText = text
            clipboardSession.publishLocalUnicodeText(RDPClipboardText.toWindows(text))
            self.remoteClipboardText = text
        }
    }

    public func connect(endpoint: DeviceEndpoint, password: String?) async {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        hasBeenConnectedThisSession = false
        autoReconnectCookie = nil
        await teardown()
        guard let password, !password.isEmpty else {
            state = .awaitingPassword
            return
        }
        lastEndpoint = endpoint
        lastPassword = password
        let generation = self.generation
        await establish(endpoint: endpoint, password: password, generation: generation)
    }

    public func disconnect() async {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        hasBeenConnectedThisSession = false
        autoReconnectCookie = nil
        await teardown()
        state = .idle
    }

    public func markFirstFrameReceived() {
        hasReceivedFirstFrame = true
    }

    private func establish(endpoint: DeviceEndpoint, password: String, generation: Int) async {
        if case .reconnecting = state {
            // Keep `.reconnecting(attempt:)` visible while re-brokering.
        } else {
            state = .connecting(.authenticating)
        }

        let username = endpoint.username ?? ""
        tokens.account = username
        let size = initialDesktopSize()
        lastRequestedDesktopSize = (UInt32(size.width), UInt32(size.height))
        let cookie = autoReconnectCookie

        let prepared: RDPAVDPreparedConnection
        do {
            prepared = try await RDPAVDConnection.prepare(
                rdpFileText: endpoint.connectionFile ?? "",
                username: username,
                password: password,
                desktopWidth: size.width,
                desktopHeight: size.height,
                clientName: "Regi",
                autoReconnectCookie: cookie,
                tokenProvider: { [weak self] request in
                    guard let self else {
                        throw RDPAVDError.tokenUnavailable("RDP backend was deallocated")
                    }
                    guard let token = await self.accessToken(for: request, generation: generation) else {
                        throw RDPAVDError.tokenUnavailable("no Microsoft Entra token for \(request.scope): sign in again")
                    }
                    return token
                }
            )
        } catch let error as RDPAVDError {
            guard generation == self.generation else { return }
            if case .tokenUnavailable = error {
                stopReconnecting()
                state = .failed(error.localizedDescription)
            } else {
                handleConnectFailure(error.localizedDescription)
            }
            return
        } catch {
            guard generation == self.generation else { return }
            handleConnectFailure(error.localizedDescription)
            return
        }

        guard generation == self.generation else { return }

        log.info("RDP prepared: host=\(prepared.configuration.host, privacy: .public):\(prepared.configuration.port, privacy: .public) avd=\(prepared.isAVDBrokered, privacy: .public) pin=\(prepared.expectedCertificateSHA256 != nil, privacy: .public) cookie=\(prepared.configuration.redirectionPasswordCookie != nil, privacy: .public)")

        currentConnectionType = prepared.isAVDBrokered ? .relay : .host
        let counters = RDPStatsCounters()
        statsCounters = counters
        statsAnchor = (Date(), counters.snapshot())

        let cancellation = RDPConnectionCancellation()
        let presenter = self.presenter
        let pointerMapper = self.pointerMapper
        let converter = RDPFrameConverter()
        let pinErrorBox = LockedBox<RDPAVDError?>(nil)

        let decodeQueue = RDPFrameDecodeQueue(
            shouldCancel: { cancellation.isCancelled },
            onDecoded: { presentation, _, _, timing in
                converter.present(presentation, to: presenter, pointerMapper: pointerMapper)
                counters.recordFrame(
                    decodeTimeMs: timing.totalMilliseconds,
                    codecName: presentation.frame.codecName
                )
            },
            onDecodeFailed: { _, message in
                log.warning("RDP frame decode failed: \(message, privacy: .public)")
            }
        )

        let finished = DispatchSemaphore(value: 0)
        let run = ActiveRun(cancellation: cancellation, decodeQueue: decodeQueue, finished: finished)
        activeRun = run

        let certHandler = prepared.makeCertificateHandler(cancellation: cancellation) { pinError in
            pinErrorBox.value = pinError
        }

        let configuration = prepared.configuration
        let onServerRedirection = prepared.onServerRedirection
        let onInputReady: @Sendable (RDPInputSession) -> Void = { [weak self] session in
            Task { @MainActor [weak self] in
                self?.inputBecameReady(session, generation: generation)
            }
        }
        let onDisplayControlReady: RDPDisplayControlSessionHandler = { [weak self] session in
            Task { @MainActor [weak self] in
                self?.displayControlBecameReady(session, generation: generation)
            }
        }
        let onRemotePointer: RDPRemotePointerHandler = { [weak self] update in
            guard let cursor = Self.remoteCursor(for: update) else { return }
            Task { @MainActor [weak self] in
                self?.pointerUpdated(cursor, generation: generation)
            }
        }
        let onClipboardReady: @Sendable (RDPClipboardSession) -> Void = { [weak self] session in
            Task { @MainActor [weak self] in
                self?.clipboardBecameReady(session, generation: generation)
            }
        }
        let onClipboardText: RDPClipboardTextHandler = { [weak self] text, _ in
            let normalized = RDPClipboardText.fromWindows(text)
            Task { @MainActor [weak self] in
                self?.remoteCopied(normalized, generation: generation)
            }
        }
        let onWireReceive: RDPWireReceiveHandler = { sample in
            counters.recordWireReceive(byteCount: sample.byteCount)
        }
        let onSessionEnded: @Sendable (RDPConnectionReport, RDPAVDError?) -> Void = { [weak self] report, pinError in
            Task { @MainActor [weak self] in
                self?.sessionEnded(report: report, pinError: pinError, generation: generation)
            }
        }
        Thread.detachNewThread {
            let report = RDPSessionClient().run(
                configuration: configuration,
                onGraphicsFrame: { frame in
                    try decodeQueue.submitAndWait(
                        frame,
                        receivedAt: Date(),
                        shouldContinue: { !cancellation.isCancelled }
                    ).requirePresented()
                },
                onRemotePointer: onRemotePointer,
                onInputReady: onInputReady,
                onDisplayControlReady: onDisplayControlReady,
                onClipboardReady: onClipboardReady,
                onClipboardText: onClipboardText,
                onCertificate: certHandler,
                onServerRedirection: onServerRedirection,
                onWireReceive: onWireReceive,
                cancellation: cancellation
            )
            decodeQueue.cancel()
            finished.signal()
            let pinError = pinErrorBox.value
            onSessionEnded(report, pinError)
        }
    }

    private func inputBecameReady(_ session: RDPInputSession, generation: Int) {
        guard generation == self.generation else { return }
        inputSession = session
        hasBeenConnectedThisSession = true
        reconnectAttempt = 0
        state = .connected
        textClipboard.isAvailable = clipboardSession != nil
        startStatsLoop()
    }

    private func displayControlBecameReady(_ session: RDPDisplayControlSession, generation: Int) {
        guard generation == self.generation else { return }
        displayControlSession = session
        if let preferred = preferredDesktopSize,
           lastRequestedDesktopSize.map({ $0 != preferred }) ?? true
        {
            sendDesktopResize(preferred)
        }
    }

    private func pointerUpdated(_ cursor: RemoteCursor, generation: Int) {
        guard generation == self.generation else { return }
        if remoteCursor != cursor {
            remoteCursor = cursor
        }
    }

    private func clipboardBecameReady(_ session: RDPClipboardSession, generation: Int) {
        guard generation == self.generation else { return }
        clipboardSession = session
        textClipboard.isAvailable = (state == .connected)
        let awaitingRemote = session.startFetchingRemoteCopies()
        if !awaitingRemote, let local = localClipboardText, !local.isEmpty {
            session.publishLocalUnicodeText(RDPClipboardText.toWindows(local))
        }
    }

    private func remoteCopied(_ text: String, generation: Int) {
        guard generation == self.generation else { return }
        remoteClipboardText = text
        textClipboard.onRemoteText?(text)
    }

    private func sessionEnded(report: RDPConnectionReport, pinError: RDPAVDError?, generation: Int) {
        guard generation == self.generation else { return }
        if let cookie = report.rdpAutoReconnectCookie {
            autoReconnectCookie = cookie
        }
        activeRun = nil
        inputSession = nil
        displayControlSession = nil
        clipboardSession = nil
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        lastRequestedDesktopSize = nil
        stopStatsLoop()
        remoteCursor = nil
        heldKeys.removeAll()
        heldModifiers.removeAll()
        pointerMapper.reset()
        textClipboard.isAvailable = false
        remoteClipboardText = nil

        if let pinError {
            // Certificate pin mismatch is terminal: never auto-reconnect.
            stopReconnecting()
            state = .failed(pinError.localizedDescription)
            return
        }
        let reason = report.error ?? "Disconnected"
        log.info("RDP session ended: stage=\(report.stage, privacy: .public) failure=\(String(describing: report.failure), privacy: .public) credSSP=\(String(describing: report.credSSPVersion), privacy: .public) protocols=\((report.selectedProtocols ?? []).joined(separator: ","), privacy: .public) target=\(report.targetHost, privacy: .public):\(report.targetPort, privacy: .public) error=\(reason, privacy: .public)")
        if let terminal = Self.terminalState(for: report.failure, reason: reason) {
            stopReconnecting()
            if case .awaitingPassword = terminal {
                lastPassword = nil
            }
            state = terminal
            return
        }
        if hasBeenConnectedThisSession {
            log.info("RDP session ended after connecting (\(reason, privacy: .public)); scheduling reconnect")
            scheduleReconnect()
        } else {
            state = .failed(reason)
        }
    }

    private func stopReconnecting() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
    }

    /// Maps non-retryable authentication/authorization failures to a terminal
    /// `KVMState` so Regi prompts for a new password instead of hammering AD
    /// (and locking out the account) or getting stuck on a stale Keychain entry.
    nonisolated static func terminalState(for failure: RDPConnectionFailure?, reason: String) -> KVMState? {
        guard let failure else { return nil }
        switch failure {
        case .credentialsRequired, .credSSPClosedAfterCredentials:
            return .awaitingPassword
        case .credSSP(let status):
            switch status {
            case .wrongPassword, .logonFailure, .noSuchUser:
                return .awaitingPassword
            default:
                return .failed(reason)
            }
        case .earlyUserAuthorizationDenied:
            return .failed(reason)
        default:
            return nil
        }
    }

    private func handleConnectFailure(_ message: String) {
        if hasBeenConnectedThisSession {
            scheduleReconnect()
        } else {
            state = .failed(message)
        }
    }

    /// Exponential backoff: 1, 2, 4, 8, 16, capped at 30 s. Mirrors `VNCBackend`.
    private func scheduleReconnect() {
        guard let endpoint = lastEndpoint, let password = lastPassword else {
            state = .failed("Connection lost")
            return
        }
        reconnectAttempt += 1
        let backoff = min(30, 1 << min(reconnectAttempt - 1, 4))
        log.info("scheduling RDP reconnect attempt \(self.reconnectAttempt, privacy: .public) in \(backoff, privacy: .public)s")
        state = .reconnecting(attempt: reconnectAttempt)
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(backoff))
            guard let self, !Task.isCancelled else { return }
            self.generation += 1
            let generation = self.generation
            await self.establish(endpoint: endpoint, password: password, generation: generation)
        }
    }

    private func accessToken(for request: RDPAVDTokenRequest, generation: Int) async -> String? {
        guard generation == self.generation else { return nil }
        return await tokens.accessToken(for: request)
    }

    private func teardown() async {
        generation += 1
        tokens.cancelSignIn()
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        lastRequestedDesktopSize = nil
        stopStatsLoop()
        latestStats = nil
        statsHistory = []
        remoteCursor = nil
        heldKeys.removeAll()
        heldModifiers.removeAll()
        pointerMapper.reset()
        inputSession = nil
        displayControlSession = nil
        clipboardSession = nil
        textClipboard.isAvailable = false
        remoteClipboardText = nil
        guard let run = activeRun else { return }
        activeRun = nil
        // Off the main actor: cancelling waits for the session thread, and a
        // redirect token request may have been waiting for the main actor.
        await Task.detached {
            run.stopAndWait()
        }.value
    }

    public func setPreferredDesktopSize(width: Int, height: Int) {
        guard width >= 200, height >= 200 else { return }
        let clamped = Self.clampedDesktopSize(width: width, height: height)
        preferredDesktopSize = clamped
        guard displayControlSession != nil,
              lastRequestedDesktopSize.map({ $0 != clamped }) ?? true
        else { return }

        resizeDebounceTask?.cancel()
        resizeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.sendDesktopResize(clamped)
        }
    }

    private func sendDesktopResize(_ size: (width: UInt32, height: UInt32)) {
        guard let session = displayControlSession, !session.isEnded else { return }
        guard lastRequestedDesktopSize.map({ $0 != size }) ?? true else { return }
        lastRequestedDesktopSize = size
        session.sendSingleMonitorLayout(width: size.width, height: size.height)
    }

    /// Initial desktop size for `connect`: the window's reported bounds when
    /// known, otherwise a reasonable 1280×800 default until Display Control
    /// resizes to match the live window.
    private func initialDesktopSize() -> (width: UInt16, height: UInt16) {
        if let preferred = preferredDesktopSize {
            return (UInt16(clamping: preferred.width), UInt16(clamping: preferred.height))
        }
        return (1280, 800)
    }

    /// Clamps dimensions to `[MS-RDPEDISP] 2.2.2.2.1` limits (200...8192, even width).
    nonisolated static func clampedDesktopSize(width: Int, height: Int) -> (width: UInt32, height: UInt32) {
        let clampedW = min(max(width, 200), 8192) & ~1
        let clampedH = min(max(height, 200), 8192)
        return (UInt32(clampedW), UInt32(clampedH))
    }

    nonisolated static func remoteCursor(for update: RDPRemotePointerUpdate) -> RemoteCursor? {
        switch update {
        case .hidden:
            return .hidden
        case .systemDefault:
            return .systemDefault
        case .image(let image), .cachedImage(let image):
            guard let bitmap = RDPRemotePointerBitmap(image) else { return nil }
            return .rgba(
                width: bitmap.width,
                height: bitmap.height,
                bytesPerRow: bitmap.bytesPerRow,
                pixels: bitmap.pixels,
                hotSpotX: Int(bitmap.hotSpot.x),
                hotSpotY: Int(bitmap.hotSpot.y)
            )
        case .position, .unresolvedCachedImage:
            return nil
        }
    }

    // MARK: - Stats

    private func startStatsLoop() {
        statsTask?.cancel()
        statsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { break }
                self.sampleStats()
            }
        }
    }

    private func stopStatsLoop() {
        statsTask?.cancel()
        statsTask = nil
        statsCounters = nil
        statsAnchor = nil
    }

    private func sampleStats() {
        guard case .connected = state, let counters = statsCounters else { return }
        let now = Date()
        let snap = counters.snapshot()
        guard let anchor = statsAnchor else {
            statsAnchor = (now, snap)
            return
        }
        let dt = now.timeIntervalSince(anchor.time)
        guard dt > 0 else { return }

        let deltaFrames = snap.framesPresented - anchor.snapshot.framesPresented
        let deltaDecodeMs = snap.decodeTimeMs - anchor.snapshot.decodeTimeMs
        let fps = Double(deltaFrames) / dt
        let decodePerFrameMs = deltaFrames > 0 ? deltaDecodeMs / Double(deltaFrames) : nil
        let codec = snap.lastCodecName.map(Self.codecDisplayName) ?? latestStats?.codec

        let sample = ConnectionStats(
            timestamp: now,
            roundTripTimeMs: nil,
            jitterMs: nil,
            packetsReceived: snap.packetsReceived,
            packetsLost: 0,
            connectionType: currentConnectionType,
            framesPerSecond: fps,
            codec: codec,
            freezeCount: 0,
            totalFreezesDurationSec: 0,
            decodeTimePerFrameMs: decodePerFrameMs,
            playbackDelayMs: nil,
            endToEndLatencyMs: nil,
            traffic: [.other: ByteCounts(received: snap.bytesReceived, sent: 0)]
        )
        latestStats = sample
        statsHistory.append(sample)
        let overshoot = statsHistory.count - Self.maxStatsHistory
        if overshoot > 0 { statsHistory.removeFirst(overshoot) }
        statsAnchor = (now, snap)
    }

    nonisolated static func codecDisplayName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "avc444v2": return "H.264 (AVC444v2)"
        case "avc444": return "H.264 (AVC444)"
        case "avc420": return "H.264 (AVC420)"
        case "remotefx", "rfx": return "RemoteFX"
        case "clearcodec": return "ClearCodec"
        case "uncompressed": return "Uncompressed"
        default: return raw
        }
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
        inputSession?.send(.keyboard(
            scancode: RDPKeyboardScancode(code: UInt16(scancode.code), isExtended: scancode.extended),
            isReleased: !down
        ))
    }

    public func sendPointerMotion(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) {
        let events = pointerMapper.pointer(normalizedX: normalizedX, normalizedY: normalizedY, buttons: buttons)
        if !events.isEmpty {
            inputSession?.send(events)
        }
    }

    public func sendPointerButtonChange(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) {
        let events = pointerMapper.pointer(normalizedX: normalizedX, normalizedY: normalizedY, buttons: buttons)
        if !events.isEmpty {
            inputSession?.send(events)
        }
    }

    // ponytail: pointer lock (relative motion) does nothing yet; a Windows
    // desktop takes absolute positions.
    public func sendMouseRelative(dx: Int8, dy: Int8, buttons: MouseButtons) {}

    public func sendWheelReport(wheelY: Int8, wheelX: Int8) {
        let events = pointerMapper.wheel(vertical: wheelY, horizontal: wheelX)
        if !events.isEmpty {
            inputSession?.send(events)
        }
    }

    // RDPKit cannot pause the stream; frames keep coming while hidden.
    public func pauseVideo() {}
    public func resumeVideo() {}
}

// MARK: - Active session handle

private final class ActiveRun: @unchecked Sendable {
    private let cancellation: RDPConnectionCancellation
    private let decodeQueue: RDPFrameDecodeQueue
    private let finished: DispatchSemaphore

    init(cancellation: RDPConnectionCancellation, decodeQueue: RDPFrameDecodeQueue, finished: DispatchSemaphore) {
        self.cancellation = cancellation
        self.decodeQueue = decodeQueue
        self.finished = finished
    }

    func stopAndWait() {
        cancellation.cancel()
        decodeQueue.cancel()
        finished.wait()
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

/// Thread-safe accumulator written on the NIO event loop (`onWireReceive`) and
/// the decode queue (`onDecoded`), sampled at 1 Hz on the main actor.
private final class RDPStatsCounters: @unchecked Sendable {
    struct Snapshot {
        var bytesReceived: Int64 = 0
        var packetsReceived: Int64 = 0
        var framesPresented: Int64 = 0
        var decodeTimeMs: Double = 0
        var lastCodecName: String?
    }

    private let lock = NSLock()
    private var state = Snapshot()

    func recordWireReceive(byteCount: Int) {
        lock.withLock {
            state.bytesReceived += Int64(max(0, byteCount))
            state.packetsReceived += 1
        }
    }

    func recordFrame(decodeTimeMs: Double, codecName: String) {
        lock.withLock {
            state.framesPresented += 1
            state.decodeTimeMs += max(0, decodeTimeMs)
            if !codecName.isEmpty {
                state.lastCodecName = codecName
            }
        }
    }

    func snapshot() -> Snapshot {
        lock.withLock { state }
    }
}

// MARK: - Frame presentation (serial on RDPFrameDecodeQueue)

/// Converts decoded `CVImageBuffer`s directly into `VideoFramePresenter`'s
/// pooled IOSurface-backed 32-bit BGRA buffers, cropping to the top-left
/// `frame.width`×`frame.height` region with no intermediate staging copy.
/// Only accessed on `RDPFrameDecodeQueue`'s serial queue.
final class RDPFrameConverter: @unchecked Sendable {
    private lazy var ciContext = CIContext()
    private let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    func present(
        _ presentation: RDPDecodedFramePresentation,
        to presenter: VideoFramePresenter,
        pointerMapper: RDPPointerMapper
    ) {
        present(
            pixelBuffer: presentation.imageBuffer,
            frameWidth: Int(presentation.frame.width),
            frameHeight: Int(presentation.frame.height),
            to: presenter,
            pointerMapper: pointerMapper
        )
    }

    func present(
        pixelBuffer: CVPixelBuffer,
        frameWidth: Int,
        frameHeight: Int,
        to presenter: VideoFramePresenter,
        pointerMapper: RDPPointerMapper
    ) {
        let bufferWidth = CVPixelBufferGetWidth(pixelBuffer)
        let bufferHeight = CVPixelBufferGetHeight(pixelBuffer)
        let width = min(frameWidth, bufferWidth)
        let height = min(frameHeight, bufferHeight)
        guard width > 0, height > 0 else { return }

        pointerMapper.setFrameSize(width: width, height: height)

        let isBGRA = CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
        presenter.present(width: width, height: height) { dstBuffer in
            if isBGRA {
                return Self.copyOpaqueBGRA(
                    from: pixelBuffer,
                    to: dstBuffer,
                    width: width,
                    height: height
                )
            }
            // VideoToolbox direct H.264 surfaces can arrive as NV12 (420v/420f);
            // crop the top-left frame rect and render on GPU straight into the
            // destination IOSurface buffer in sRGB (NV12 has implicit alpha 1.0).
            var ciImage = CIImage(cvImageBuffer: pixelBuffer)
            let cropY = CGFloat(bufferHeight - height)
            if cropY != 0 || bufferWidth != width {
                ciImage = ciImage
                    .cropped(to: CGRect(x: 0, y: cropY, width: CGFloat(width), height: CGFloat(height)))
                    .transformed(by: CGAffineTransform(translationX: 0, y: -cropY))
            }
            ciContext.render(
                ciImage,
                to: dstBuffer,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                colorSpace: sRGBColorSpace
            )
            return true
        }
    }

    private static func copyOpaqueBGRA(
        from src: CVPixelBuffer,
        to dst: CVPixelBuffer,
        width: Int,
        height: Int
    ) -> Bool {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        guard let srcBase = CVPixelBufferGetBaseAddress(src),
              let dstBase = CVPixelBufferGetBaseAddress(dst)
        else { return false }

        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(src)
        let dstBytesPerRow = CVPixelBufferGetBytesPerRow(dst)
        let rowBytes = width * 4
        guard srcBytesPerRow >= rowBytes, dstBytesPerRow >= rowBytes else { return false }

        var srcView = vImage_Buffer(
            data: srcBase,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: srcBytesPerRow
        )
        var dstView = vImage_Buffer(
            data: dstBase,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: dstBytesPerRow
        )
        // Overwrite byte 3 (alpha in little-endian 32BGRA: [B, G, R, A]) with 0xFF
        // so transparent XRGB pixels from RDP codecs never render see-through on CALayer.
        // In vImage's ARGB8888 channel mask, 0x8/0x4/0x2/0x1 map to bytes 0/1/2/3.
        let err = vImageOverwriteChannelsWithScalar_ARGB8888(
            0xFF,
            &srcView,
            &dstView,
            0x1,
            vImage_Flags(kvImageNoFlags)
        )
        return err == kvImageNoError
    }
}

// MARK: - Pointer scaling & clipboard edge conversions

/// Scales Regi's 0...32767 normalized pointer coordinates to the latest decoded
/// frame, tracks held buttons so only changed buttons are sent, and turns wheel
/// notches into 120-unit RDP wheel events. Thread-safe across the decode queue
/// (frame size updates) and the main actor (pointer/wheel input).
final class RDPPointerMapper: @unchecked Sendable {
    private let lock = NSLock()
    private var frameWidth = 0
    private var frameHeight = 0
    private var lastX: UInt16 = 0
    private var lastY: UInt16 = 0
    private var heldButtons: MouseButtons = []

    func setFrameSize(width: Int, height: Int) {
        lock.withLock {
            frameWidth = max(0, width)
            frameHeight = max(0, height)
        }
    }

    func reset() {
        lock.withLock {
            frameWidth = 0
            frameHeight = 0
            lastX = 0
            lastY = 0
            heldButtons = []
        }
    }

    func pointer(normalizedX: Int32, normalizedY: Int32, buttons: MouseButtons) -> [RDPSlowPathInputEvent] {
        lock.withLock {
            guard frameWidth > 0, frameHeight > 0 else { return [] }
            let x = Self.scale(normalizedX, pixels: frameWidth)
            let y = Self.scale(normalizedY, pixels: frameHeight)
            lastX = x
            lastY = y

            var events: [RDPSlowPathInputEvent] = [.pointerMove(x: x, y: y)]
            let previous = heldButtons
            heldButtons = buttons

            let mapping: [(MouseButtons, RDPPointerButton)] = [
                (.left, .left),
                (.right, .right),
                (.middle, .middle),
            ]
            for (mask, button) in mapping {
                let wasDown = previous.contains(mask)
                let isDown = buttons.contains(mask)
                if wasDown != isDown {
                    events.append(.pointerButton(button: button, isDown: isDown, x: x, y: y))
                }
            }
            return events
        }
    }

    /// One event of 120 units (WHEEL_DELTA) per notch, capped at 8 per axis.
    /// Positive is up (vertical) and right (horizontal), matching `RDPKit`.
    func wheel(vertical: Int8, horizontal: Int8) -> [RDPSlowPathInputEvent] {
        lock.withLock {
            var events: [RDPSlowPathInputEvent] = []
            let vNotches = Int(vertical)
            if vNotches != 0 {
                let delta = vNotches > 0 ? 120 : -120
                for _ in 0 ..< min(abs(vNotches), 8) {
                    events.append(.verticalWheel(rotation: delta, x: lastX, y: lastY))
                }
            }
            let hNotches = Int(horizontal)
            if hNotches != 0 {
                let delta = hNotches > 0 ? 120 : -120
                for _ in 0 ..< min(abs(hNotches), 8) {
                    events.append(.horizontalWheel(rotation: delta, x: lastX, y: lastY))
                }
            }
            return events
        }
    }

    private static func scale(_ value: Int32, pixels: Int) -> UInt16 {
        let clamped = UInt32(min(max(value, 0), 32767))
        return UInt16(clamped * UInt32(pixels - 1) / 32767)
    }
}

enum RDPClipboardText {
    /// Converts macOS `\n` (or mixed `\r\n`/`\n`) line endings to Windows `\r\n`.
    static func toWindows(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
    }

    /// Converts Windows `\r\n` line endings to macOS `\n` and strips NUL characters.
    static func fromWindows(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\0", with: "")
    }
}
